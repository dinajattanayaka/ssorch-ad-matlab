#!/bin/bash
#SBATCH --job-name=baseline_comparison_nearrt_band_false_%a
#SBATCH --partition=gen05_skylake
#SBATCH --time=01:00:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=6G
#SBATCH --array=9,18                         # One task per (weight point, method): task = (point - 1) * 9 + method index, see the knobs below. Default: the two tasks not run yet.
#SBATCH --output=logs/nearrt_band/no_du_kpi_cu/baseline_comparison/out_baseline_comparison_%A_%a.log
#SBATCH --error=logs/nearrt_band/no_du_kpi_cu/baseline_comparison/error_baseline_comparison_%A_%a.log

set -euo pipefail

module load matlab/2025b

# Keep MATLAB within your Slurm CPU allocation
export OMP_NUM_THREADS=${SLURM_CPUS_PER_TASK}
export MKL_NUM_THREADS=${SLURM_CPUS_PER_TASK}
export MATLAB_NUM_THREADS=${SLURM_CPUS_PER_TASK}

# -------- paths (relative to the repository root, where sbatch is run) --------
ROOT="${SLURM_SUBMIT_DIR}"   # submit from the repository root
SRC_DIR="${ROOT}/matlab/src"
RESULTS_DIR="${ROOT}/results/nearrt_band/no_du_kpi_cu/baseline_comparison"
LOGS_DIR="${ROOT}/logs/nearrt_band/no_du_kpi_cu/baseline_comparison"     # must already exist before sbatch is run -- see --output/--error above
ERROR_LOG="${LOGS_DIR}/error_baseline_comparison.log"

mkdir -p "${RESULTS_DIR}"   # safe here: only needed once MATLAB runs, unlike LOGS_DIR above

# A task that is killed while appending to a result CSV can leave a *.lock directory in
# RESULTS_DIR. Delete stale *.lock directories (and any partial result files) there before
# resubmitting, otherwise every later append at that file waits for the lock to time out.


# -------- explicit knobs --------
# Baseline methods, in method order: ssorch (the reference), edge_only, centralized_only, self_light,
# self_heavy, greedy, greedy_priority, random, greedy_priority_exchange. Defined in baseline_mask.m
# (masked MILPs) and baseline_heuristic.m (solver-free).
# The array covers (weight point x method): task = (point - 1) * <number of methods> + method index.
# With the nine methods below, point 1 (thirds) is tasks 1-9 and point 2 (performance-dominant) is
# tasks 10-18. Run so far: tasks 1-8, and tasks 10-17 (they ran as tasks 9-16 while the list still
# had eight methods). The default --array above is the two tasks that have not been run: 9 and 18,
# both greedy_priority_exchange. The driver APPENDS to the result CSVs, so never submit a task that
# has already run (a repeat adds duplicate rows). Give --array explicitly for a subset, for example
# sbatch --array=18 <this script>.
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
METHOD_IDX=$(( (TASK - 1) % N_METHODS + 1 ))    # 1-based method index, as call_baseline_comparison expects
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
    w = which('call_baseline_comparison'); \
    fprintf('Using call_baseline_comparison at: %s\n', w); \
    mlist = ${METHODS}; \
    assert(${METHOD_IDX} <= numel(mlist), 'Array index ${METHOD_IDX} exceeds the %d listed methods.', numel(mlist)); \
    fprintf('Starting baseline comparison: array task ${TASK} = weight point $((POINT_IDX + 1)), method ${METHOD_IDX}/%d (%s) | PerfFrac=${PERF_FRAC} CpuFrac=${CPU_FRAC}\n', numel(mlist), mlist{${METHOD_IDX}}); \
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
    opts.ErrorLog='${ERROR_LOG}'; \
    call_baseline_comparison(${METHOD_IDX}, opts); \
    fprintf('Finished task ${METHOD_IDX}/%d\n', numel(mlist)); \
catch ME; \
    fprintf(2,'ERROR task ${METHOD_IDX}: %s\n', ME.message); \
    exit(1); \
end"
