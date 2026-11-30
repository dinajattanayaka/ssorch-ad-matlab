#!/bin/bash
#SBATCH --job-name=bw_highspy_reduced60_nearrt_band_false_%a
#SBATCH --partition=gen05_skylake
#SBATCH --time=02:00:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=6G
#SBATCH --array=1-18                         # One task per (weight point, method): task = (point - 1) * 9 + method index, see the knobs below. Default: all 18 tasks.
#SBATCH --output=logs/nearrt_band/no_du_kpi_cu/bw_highspy_reduced60/out_bw_highspy_%A_%a.log
#SBATCH --error=logs/nearrt_band/no_du_kpi_cu/bw_highspy_reduced60/error_bw_highspy_%A_%a.log

set -euo pipefail

module load matlab/2025b

# Keep MATLAB within your Slurm CPU allocation
export OMP_NUM_THREADS=${SLURM_CPUS_PER_TASK}
export MKL_NUM_THREADS=${SLURM_CPUS_PER_TASK}
export MATLAB_NUM_THREADS=${SLURM_CPUS_PER_TASK}

# -------- bandwidth-cap set --------
# Link caps of algo_bw_highspy.m: "tight" (the caps of the other families, E2/F1 300 and O1/A1 50 kbps) or "reduced60"
# (every link cap at 60% of them: E2/F1 180 and O1/A1 30 kbps; the CPU caps do not change). Same seeds,
# requests and topologies as the baseline_comparison runs. The results and logs go to bw_highspy_<set> folders, and
# the result file names end in _bw_<set>. The two #SBATCH log paths above cannot use this variable: keep
# them in sync with it.
BW_SET="reduced60"

# -------- solver --------
# The MILP-based methods solve with HiGHS through highspy: solve_milp_highspy.m hands each model to
# highs_solve.py, run by SOLVER_PYTHON, which needs NumPy and highspy HIGHS_VERSION. The check below stops
# the job before MATLAB starts if that Python cannot import highspy or reports another version; the
# driver repeats the check from inside MATLAB before the first seed.
SOLVER_PYTHON="${SLURM_SUBMIT_DIR}/.venv/bin/python3"   # the repository's .venv (requirements.txt)
HIGHS_VERSION="1.12.0"

# -------- paths (relative to the repository root, where sbatch is run) --------
ROOT="${SLURM_SUBMIT_DIR}"   # submit from the repository root
SRC_DIR="${ROOT}/matlab/src"
RESULTS_DIR="${ROOT}/results/nearrt_band/no_du_kpi_cu/bw_highspy_${BW_SET}"
LOGS_DIR="${ROOT}/logs/nearrt_band/no_du_kpi_cu/bw_highspy_${BW_SET}"     # must already exist before sbatch is run -- see --output/--error above
ERROR_LOG="${LOGS_DIR}/error_bw_highspy.log"

if [[ ! -d "${LOGS_DIR}" ]]; then
    echo "Log folder ${LOGS_DIR} does not exist: create it, and check that the #SBATCH --output/--error paths match BW_SET." >&2
    exit 1
fi
mkdir -p "${RESULTS_DIR}"   # safe here: only needed once MATLAB runs, unlike LOGS_DIR above

# Fail fast: the solver's Python must import highspy and report HIGHS_VERSION.
FOUND_HIGHS=$("${SOLVER_PYTHON}" -c "import numpy, highspy; print(highspy.Highs().version())" 2>&1 | tail -n 1) || {
    echo "Cannot import highspy with ${SOLVER_PYTHON}: ${FOUND_HIGHS}" >&2
    exit 1
}
if [[ "${FOUND_HIGHS}" != "${HIGHS_VERSION}" ]]; then
    echo "highspy reports version ${FOUND_HIGHS} with ${SOLVER_PYTHON}; this run requires ${HIGHS_VERSION}." >&2
    exit 1
fi

# A task that is killed while appending to a result CSV can leave a *.lock directory in
# RESULTS_DIR. Delete stale *.lock directories (and any partial result files) there before
# resubmitting, otherwise every later append at that file waits for the lock to time out.


# -------- explicit knobs --------
# Baseline methods, in method order: ssorch (the reference), edge_only, centralized_only, self_light,
# self_heavy, greedy, greedy_priority, random, greedy_priority_exchange. Defined in baseline_mask.m
# (masked MILPs) and baseline_heuristic.m (solver-free).
# The array covers (weight point x method): task = (point - 1) * <number of methods> + method index.
# With the nine methods below, point 1 (thirds) is tasks 1-9 and point 2 (performance-dominant) is
# tasks 10-18. The default --array above is all 18 tasks. The driver APPENDS to the result CSVs, so
# never submit a task that has already run (a repeat adds duplicate rows). Give --array explicitly for
# a subset, for example sbatch --array=10-18 <this script>.
METHODS="{'ssorch','edge_only','centralized_only','self_light','self_heavy','greedy','greedy_priority','random','greedy_priority_exchange'}"

# Weight points, in array order, as the fractions w_Perf and w_CPU (w_Req = 1 - w_Perf - w_CPU).
# Point 1: exact thirds. Point 2: performance-dominant, [w_Req, w_Perf, w_CPU] = [0.1, 0.8, 0.1].
# Pasted as MATLAB expressions below, not typed decimals, so 1/3 is the same bit-exact double MATLAB
# itself produces. To add a point, append to both lists and widen --array by the number of methods.
PERF_FRACS=("1/3" "0.8")
CPU_FRACS=("1/3" "0.1")

N_METHODS=$(( $(printf '%s' "${METHODS}" | tr -cd ',' | wc -c) + 1 ))   # entries in METHODS
if (( ${#PERF_FRACS[@]} != ${#CPU_FRACS[@]} )); then
    echo "PERF_FRACS and CPU_FRACS must list the same number of weight points." >&2
    exit 1
fi
TASK=${SLURM_ARRAY_TASK_ID}
POINT_IDX=$(( (TASK - 1) / N_METHODS ))         # 0-based weight point
METHOD_IDX=$(( (TASK - 1) % N_METHODS + 1 ))    # 1-based method index, as call_bw_highspy expects
if (( POINT_IDX >= ${#PERF_FRACS[@]} )); then
    echo "Array task ${TASK} is beyond the ${#PERF_FRACS[@]} listed weight point(s) x ${N_METHODS} methods." >&2
    exit 1
fi
PERF_FRAC="${PERF_FRACS[$POINT_IDX]}"
CPU_FRAC="${CPU_FRACS[$POINT_IDX]}"

BASE_WEIGHT_BUDGET=10
DU_KPI_AT_CU=false
KPI_POLICY="per_model"
DETECT_POLICY="nrt_band"  # edge_tight | nrt_band | nonrt_band
AD_SCENARIO="broad"
SCOPE_LABEL="balanced"
SCOPE_OVERRIDES="struct()"

NUM_RUNS=250
SEED_FILE="${SRC_DIR}/seeds_2025_09_22.mat"

# ---- MATLAB call ----
matlab -batch "try; \
    addpath('${SRC_DIR}'); \
    cd('${RESULTS_DIR}'); \
    w = which('call_bw_highspy'); \
    fprintf('Using call_bw_highspy at: %s\n', w); \
    fprintf('Using solve_milp_highspy at: %s\n', which('solve_milp_highspy')); \
    mlist = ${METHODS}; \
    assert(${METHOD_IDX} <= numel(mlist), 'Array index ${METHOD_IDX} exceeds the %d listed methods.', numel(mlist)); \
    fprintf('Starting bw_highspy run: array task ${TASK} = weight point $((POINT_IDX + 1)), method ${METHOD_IDX}/%d (%s) | PerfFrac=${PERF_FRAC} CpuFrac=${CPU_FRAC} BwSet=${BW_SET} HiGHS=${HIGHS_VERSION}\n', numel(mlist), mlist{${METHOD_IDX}}); \
    opts = struct(); \
    opts.Methods=mlist; \
    opts.PerfFrac=${PERF_FRAC}; \
    opts.CpuFrac=${CPU_FRAC}; \
    opts.NumRuns=${NUM_RUNS}; \
    opts.SeedFile='${SEED_FILE}'; \
    opts.BaseWeightBudget=${BASE_WEIGHT_BUDGET}; \
    opts.DuKpiAtCu=${DU_KPI_AT_CU}; \
    opts.KpiConfigPolicy='${KPI_POLICY}'; \
    opts.DetectConfigPolicy='${DETECT_POLICY}'; \
    opts.AdScenario='${AD_SCENARIO}'; \
    opts.ScopeLabel='${SCOPE_LABEL}'; \
    opts.ScopeOverrides=${SCOPE_OVERRIDES}; \
    opts.BwSet='${BW_SET}'; \
    opts.SolverPython='${SOLVER_PYTHON}'; \
    opts.HighsVersion='${HIGHS_VERSION}'; \
    opts.ErrorLog='${ERROR_LOG}'; \
    call_bw_highspy(${METHOD_IDX}, opts); \
    fprintf('Finished task ${METHOD_IDX}/%d\n', numel(mlist)); \
catch ME; \
    fprintf(2,'ERROR task ${METHOD_IDX}: %s\n', ME.message); \
    exit(1); \
end"
