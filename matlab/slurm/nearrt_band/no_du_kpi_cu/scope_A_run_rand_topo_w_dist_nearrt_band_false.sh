#!/bin/bash
#SBATCH --job-name=rand_w_dist_nearrt_band_false_%a
#SBATCH --partition=gen05_skylake
#SBATCH --time=01:00:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=6G
#SBATCH --array=1-66
#SBATCH --output=logs/nearrt_band/no_du_kpi_cu/w_dist/out_w_dist_%A_%a.log
#SBATCH --error=logs/nearrt_band/no_du_kpi_cu/w_dist/error_w_dist_%A_%a.log

set -euo pipefail

module load matlab/2025b

# Keep MATLAB within your Slurm CPU allocation
export OMP_NUM_THREADS=${SLURM_CPUS_PER_TASK}
export MKL_NUM_THREADS=${SLURM_CPUS_PER_TASK}
export MATLAB_NUM_THREADS=${SLURM_CPUS_PER_TASK}

# -------- paths (relative to the repository root, where sbatch is run) --------
ROOT="${SLURM_SUBMIT_DIR}"   # submit from the repository root
SRC_DIR="${ROOT}/matlab/src"
RESULTS_DIR="${ROOT}/results/nearrt_band/no_du_kpi_cu/w_dist"
LOGS_DIR="${ROOT}/logs/nearrt_band/no_du_kpi_cu/w_dist"     # must already exist before sbatch is run -- see --output/--error above
ERROR_LOG="${LOGS_DIR}/error_rand_topo_w_dist.log"

mkdir -p "${RESULTS_DIR}"   # safe here: only needed once MATLAB runs, unlike LOGS_DIR above

PAIR_IDX=${SLURM_ARRAY_TASK_ID}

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
    w = which('call_rand_topo_w_dist'); \
    fprintf('Using call_rand_topo_w_dist at: %s\n', w); \
    K = max(1, round(1/${FRAC_STEP})); \
    nPairs = (K+1)*(K+2)/2; \
    fprintf('Starting weight fraction sweep: pair ${PAIR_IDX}/%d (FRAC_STEP=${FRAC_STEP})\n', nPairs); \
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
    call_rand_topo_w_dist(${PAIR_IDX}, opts); \
    fprintf('Finished pair ${PAIR_IDX}/%d\n', nPairs); \
catch ME; \
    fprintf(2,'ERROR task ${PAIR_IDX}: %s\n', ME.message); \
    exit(1); \
end"
