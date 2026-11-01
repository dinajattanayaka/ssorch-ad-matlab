#!/bin/bash
#SBATCH --job-name=multimodel_nearrt_band_false_%a
#SBATCH --partition=gen05_skylake
#SBATCH --time=01:00:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=6G
#SBATCH --array=1-132                         # every task of the multimodel family; see the task table below
#SBATCH --output=logs/nearrt_band/no_du_kpi_cu/multimodel/out_multimodel_%A_%a.log
#SBATCH --error=logs/nearrt_band/no_du_kpi_cu/multimodel/error_multimodel_%A_%a.log

set -euo pipefail

module load matlab/2025b

# Keep MATLAB within your Slurm CPU allocation
export OMP_NUM_THREADS=${SLURM_CPUS_PER_TASK}
export MKL_NUM_THREADS=${SLURM_CPUS_PER_TASK}
export MATLAB_NUM_THREADS=${SLURM_CPUS_PER_TASK}

# -------- paths (relative to the repository root, where sbatch is run) --------
ROOT="${SLURM_SUBMIT_DIR}"   # submit from the repository root
SRC_DIR="${ROOT}/matlab/src"
RESULTS_DIR="${ROOT}/results/nearrt_band/no_du_kpi_cu/multimodel"
LOGS_DIR="${ROOT}/logs/nearrt_band/no_du_kpi_cu/multimodel"     # must already exist before sbatch is run -- see --output/--error above
ERROR_LOG="${LOGS_DIR}/error_multimodel.log"

mkdir -p "${RESULTS_DIR}"   # safe here: only needed once MATLAB runs, unlike LOGS_DIR above

# A task that is killed while appending to a result CSV can leave a *.lock directory in
# RESULTS_DIR. Delete stale *.lock directories (and any partial result files) there before
# resubmitting, otherwise every later append at that file waits for the lock to time out.

# -------- task table --------
# call_multimodel numbers its 132 tasks by Q, then weight-sweep grid point (its default QValues):
#   task = (q - 1) * 66 + k
#   Tasks 1-66 are Q = 2 and tasks 67-132 are Q = 8 (the number of models, i.e. no cap).
#   Grid point k is the weight-sweep (w_dist) task k: FRAC_STEP 0.1, descending w_Perf, ascending w_CPU.
#   All nodes are AD-active.
# Print the table with call_multimodel("list"). Each task writes
#   result_multimodel_q_<Q>_perf_<..>_cpu_<..>_req_<..>.csv in RESULTS_DIR.
# The driver APPENDS to the result CSVs, so never submit a task that has already run (a repeat adds
# duplicate rows). Give --array explicitly for a subset, for example a first check with
# sbatch --array=1 <this script>, then sbatch --array=2-132 <this script>.

TASK=${SLURM_ARRAY_TASK_ID}

# -------- explicit knobs --------
FRAC_STEP=0.1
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
    fprintf('Using call_multimodel at: %s\n', which('call_multimodel')); \
    fprintf('Using algo_additional_formulation_parts at: %s\n', which('algo_additional_formulation_parts')); \
    opts = struct(); \
    opts.FracStep=${FRAC_STEP}; \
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
    call_multimodel(${TASK}, opts); \
    fprintf('Finished task ${TASK}\n'); \
catch ME; \
    fprintf(2,'ERROR task ${TASK}: %s\n', ME.message); \
    exit(1); \
end"
