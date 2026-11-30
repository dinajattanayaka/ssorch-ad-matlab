"""Solve one MILP with HiGHS through highspy, for solve_milp_highspy.m.

Usage: <python> highs_solve.py <input file> <output file>

Needs NumPy and highspy only. solve_milp_highspy.m writes the model in the binary format below, calls this
script through system() and reads the result back. The problem is intlinprog's:

    minimize f'x  subject to  A x <= b,  Aeq x = beq,  lb <= x <= ub,  x(intcon) integer.

Why this exists: MATLAB R2025b's intlinprog runs its bundled HiGHS 1.7.1, which returned non-optimal solutions
marked optimal on some of the models built by solve_milp.m (intlinprog offers no switch for HiGHS's presolve, where
the fault was traced on one of them). HiGHS 1.12, called directly, returned the optimum on every such model
checked. Calling a pinned newer HiGHS from MATLAB keeps the same model build and the same solver family.

Input file (little-endian):
    int64[8]    n, m_ineq, m_eq, nnz_ineq, nnz_eq, n_int, FORMAT_VERSION, 0
    float64[6]  mip_rel_gap, mip_abs_gap, primal_feasibility_tolerance, mip_feasibility_tolerance,
                time_limit (s), mip_max_nodes
    float64[n]  f, then lb, then ub
    int64[nnz_ineq] row indices (0-based), int64[nnz_ineq] column indices, float64[nnz_ineq] values of A,
    float64[m_ineq] b
    the same three arrays for Aeq, then float64[m_eq] beq
    int64[n_int] integer columns (0-based)

Output file (little-endian):
    int64[8]    FORMAT_VERSION, exitflag, has_x, mip_node_count, version major, minor, patch, 0
    float64[4]  objective f'x, mip_gap, mip_dual_bound, run_time (s, HiGHS's own clock)
    float64[n]  x (NaN when has_x is 0)

exitflag follows intlinprog: 1 optimal within the gap tolerances, 2 stopped at a limit with a feasible point,
0 stopped at a limit without one, -2 infeasible, -3 unbounded. Any other HiGHS outcome raises an error, so the
caller gets a non-zero exit status instead of a result.
"""
import sys

import numpy as np
import highspy

FORMAT_VERSION = 1
OPTION_NAMES = ('mip_rel_gap', 'mip_abs_gap', 'primal_feasibility_tolerance',
                'mip_feasibility_tolerance', 'time_limit', 'mip_max_nodes')


def read_model(path):
    with open(path, 'rb') as fh:
        hdr = np.fromfile(fh, '<i8', 8)
        if hdr.size != 8:
            raise ValueError('input file too short for its header')
        n, m_ineq, m_eq, nnz_ineq, nnz_eq, n_int, version, reserved = (int(v) for v in hdr)
        if version != FORMAT_VERSION or reserved != 0:
            raise ValueError(f'input format version {version} (reserved {reserved}); '
                             f'this script reads version {FORMAT_VERSION}')
        if n <= 0 or min(m_ineq, m_eq, nnz_ineq, nnz_eq, n_int) < 0:
            raise ValueError(f'bad sizes in the header: {hdr.tolist()}')

        def take(dtype, count):
            arr = np.fromfile(fh, dtype, count)
            if arr.size != count:
                raise ValueError('input file shorter than its header says')
            return arr

        model = {'opt': take('<f8', 6)}
        model['f'], model['lb'], model['ub'] = take('<f8', n), take('<f8', n), take('<f8', n)
        model['A'] = (take('<i8', nnz_ineq), take('<i8', nnz_ineq), take('<f8', nnz_ineq))
        model['b'] = take('<f8', m_ineq)
        model['Aeq'] = (take('<i8', nnz_eq), take('<i8', nnz_eq), take('<f8', nnz_eq))
        model['beq'] = take('<f8', m_eq)
        model['intcon'] = take('<i8', n_int)
        if fh.read(1) != b'':
            raise ValueError('trailing bytes in the input file')

    for name, (rows, cols, _), m in (('A', model['A'], m_ineq), ('Aeq', model['Aeq'], m_eq)):
        if rows.size and (rows.min() < 0 or rows.max() >= m or cols.min() < 0 or cols.max() >= n):
            raise ValueError(f'an index of {name} is out of range')
    icol = model['intcon']
    if icol.size and (icol.min() < 0 or icol.max() >= n):
        raise ValueError('an integer column index is out of range')
    model.update(n=n, m_ineq=m_ineq, m_eq=m_eq)
    return model


def build_lp(model):
    """The model as a column-wise HighsLp: the rows of A first, then the rows of Aeq."""
    n, m_ineq, m_eq = model['n'], model['m_ineq'], model['m_eq']
    rows = np.concatenate([model['A'][0], model['Aeq'][0] + m_ineq])
    cols = np.concatenate([model['A'][1], model['Aeq'][1]])
    vals = np.concatenate([model['A'][2], model['Aeq'][2]])
    order = np.lexsort((rows, cols))            # by column, then by row
    rows, cols, vals = rows[order], cols[order], vals[order]
    start = np.concatenate([[0], np.cumsum(np.bincount(cols, minlength=n))])

    lp = highspy.HighsLp()
    lp.num_col_ = n
    lp.num_row_ = m_ineq + m_eq
    lp.col_cost_ = model['f']
    lp.col_lower_ = model['lb']
    lp.col_upper_ = model['ub']
    lp.row_lower_ = np.concatenate([np.full(m_ineq, -highspy.kHighsInf), model['beq']])
    lp.row_upper_ = np.concatenate([model['b'], model['beq']])
    lp.a_matrix_.format_ = highspy.MatrixFormat.kColwise
    lp.a_matrix_.num_col_ = n
    lp.a_matrix_.num_row_ = m_ineq + m_eq
    lp.a_matrix_.start_ = start.astype(np.int32)
    lp.a_matrix_.index_ = rows.astype(np.int32)
    lp.a_matrix_.value_ = vals
    integrality = [highspy.HighsVarType.kContinuous] * n
    for j in model['intcon']:
        integrality[int(j)] = highspy.HighsVarType.kInteger
    lp.integrality_ = integrality
    return lp


def set_options(h, opt):
    values = dict(zip(OPTION_NAMES, opt))
    values['mip_max_nodes'] = int(values['mip_max_nodes'])
    values.update(output_flag=False, threads=1)
    for name, value in values.items():
        if h.setOptionValue(name, value) != highspy.HighsStatus.kOk:
            raise RuntimeError(f'HiGHS refused the option {name} = {value}')
        status, read_back = h.getOptionValue(name)
        if status != highspy.HighsStatus.kOk or read_back != value:
            raise RuntimeError(f'HiGHS option {name} reads {read_back}, set {value}')


def exit_flag(model_status, has_x):
    S = highspy.HighsModelStatus
    if model_status == S.kOptimal:
        if not has_x:
            raise RuntimeError('HiGHS reports optimal without a feasible solution')
        return 1
    if model_status in (S.kInfeasible, S.kUnboundedOrInfeasible):
        return -2
    if model_status == S.kUnbounded:
        return -3
    if model_status in (S.kTimeLimit, S.kIterationLimit, S.kSolutionLimit, S.kInterrupt):
        return 2 if has_x else 0
    raise RuntimeError(f'unexpected HiGHS model status {model_status}')


def main(fin, fout):
    model = read_model(fin)
    h = highspy.Highs()
    set_options(h, model['opt'])
    if h.passModel(build_lp(model)) == highspy.HighsStatus.kError:
        raise RuntimeError('HiGHS could not load the model')
    if h.run() == highspy.HighsStatus.kError:
        raise RuntimeError(f'HiGHS run failed, model status {h.getModelStatus()}')

    info = h.getInfo()
    has_x = info.primal_solution_status == int(highspy.SolutionStatus.kSolutionStatusFeasible)
    flag = exit_flag(h.getModelStatus(), has_x)
    n = model['n']
    if has_x:
        x = np.asarray(h.getSolution().col_value, dtype=float)
        if x.size != n:
            raise RuntimeError(f'HiGHS returned {x.size} values for {n} columns')
        objective, gap = info.objective_function_value, info.mip_gap
    else:
        x = np.full(n, np.nan)
        objective, gap = np.nan, np.nan
    version = [int(p) for p in h.version().split('.')[:3]]

    with open(fout, 'wb') as fh:
        np.array([FORMAT_VERSION, flag, int(has_x), info.mip_node_count] + version + [0], '<i8').tofile(fh)
        np.array([objective, gap, info.mip_dual_bound, h.getRunTime()], '<f8').tofile(fh)
        x.astype('<f8').tofile(fh)


if __name__ == '__main__':
    if len(sys.argv) != 3:
        sys.exit('usage: highs_solve.py <input file> <output file>')
    main(sys.argv[1], sys.argv[2])
