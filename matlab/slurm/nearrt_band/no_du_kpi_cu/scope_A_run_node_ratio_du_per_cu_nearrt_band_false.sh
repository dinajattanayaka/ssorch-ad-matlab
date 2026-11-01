#!/bin/bash
#SBATCH --job-name=node_ratio_du_per_cu_nearrt_band_false_%a
#SBATCH --partition=gen05_skylake
#SBATCH --time=3-00:00:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=6G
#SBATCH --array=1-15                         # based on DUCU_LIST
#SBATCH --output=logs/nearrt_band/no_du_kpi_cu/node_ratio_du_per_cu/out_node_ratio_du_per_cu_%A_%a.log
#SBATCH --error=logs/nearrt_band/no_du_kpi_cu/node_ratio_du_per_cu/error_node_ratio_du_per_cu_%A_%a.log

set -euo pipefail

module load matlab/2025b

# Keep MATLAB within your Slurm CPU allocation
export OMP_NUM_THREADS=${SLURM_CPUS_PER_TASK}
export MKL_NUM_THREADS=${SLURM_CPUS_PER_TASK}
export MATLAB_NUM_THREADS=${SLURM_CPUS_PER_TASK}

# -------- paths (relative to the repository root, where sbatch is run) --------
ROOT="${SLURM_SUBMIT_DIR}"   # submit from the repository root
SRC_DIR="${ROOT}/matlab/src"
RESULTS_DIR="${ROOT}/results/nearrt_band/no_du_kpi_cu/node_ratio_du_per_cu"
LOGS_DIR="${ROOT}/logs/nearrt_band/no_du_kpi_cu/node_ratio_du_per_cu"     # must already exist before sbatch is run -- see --output/--error above
ERROR_LOG="${LOGS_DIR}/error_node_ratio_du_per_cu.log"

mkdir -p "${RESULTS_DIR}"   # safe here: only needed once MATLAB runs, unlike LOGS_DIR above

DEG_IDX=${SLURM_ARRAY_TASK_ID}

# -------- explicit knobs --------
# Fixed weight fractions (exact thirds -- pasted as a MATLAB expression below,
# not a decimal literal, so it evaluates to the same bit-exact 1/3 double
# MATLAB itself produces, rather than a hand-typed decimal approximation).
PERF_FRAC="1/3"
CPU_FRAC="1/3"

# Fixed topology knobs
NUM_NEARRT=4
CU_PER_NRT=3

# du_per_cu sweep (degrees), 1:15. Solve time grows with topology size
# (N = 17 + 12*du_per_cu): per-seed wall time (topology + request gen +
# solve) measured across the full 50-seed x 6-policy production batch
# averages ~0.4s at du=1, ~24s at du=10, and ~88s at du=15 (worst case
# ~145s). Every value in this range solved reliably: zero infeasible
# results and zero constraint violations across all 15 du values.
# NUM_RUNS/--time below are sized well above the slowest observed case.
DUCU_LIST="1:15"

BASE_WEIGHT_BUDGET=10
DU_KPI_AT_CU=false
KPI_POLICY="per_model"
DETECT_POLICY="nrt_band"  # edge_tight | nrt_band | nonrt_band
AD_SCENARIO="broad"
SCOPE_LABEL="balanced"
SCOPE_OVERRIDES="struct()"

NUM_RUNS=50
SEED_FILE="${SRC_DIR}/seeds_2025_09_22.mat"

# ---- MATLAB call ----
matlab -batch "try; \
    addpath('${SRC_DIR}'); \
    cd('${RESULTS_DIR}'); \
    w = which('call_node_ratio_du_per_cu'); \
    fprintf('Using call_node_ratio_du_per_cu at: %s\n', w); \
    fprintf('Starting du_per_cu sweep: index ${DEG_IDX} | NumNearRT=${NUM_NEARRT} CuPerNRT=${CU_PER_NRT} | PerfFrac=${PERF_FRAC} CpuFrac=${CPU_FRAC}\n'); \
    opts = struct(); \
    opts.PerfFrac=${PERF_FRAC}; \
    opts.CpuFrac=${CPU_FRAC}; \
    opts.NumNearRT=${NUM_NEARRT}; \
    opts.CUPerNRT=${CU_PER_NRT}; \
    opts.DuPerCUValues=[${DUCU_LIST}]; \
    opts.BaseWeightBudget=${BASE_WEIGHT_BUDGET}; \
    opts.NumRuns=${NUM_RUNS}; \
    opts.SeedFile='${SEED_FILE}'; \
    opts.DuKpiAtCu=${DU_KPI_AT_CU}; \
    opts.KpiConfigPolicy='${KPI_POLICY}'; \
    opts.DetectConfigPolicy='${DETECT_POLICY}'; \
    opts.AdScenario='${AD_SCENARIO}'; \
    opts.ScopeLabel='${SCOPE_LABEL}'; \
    opts.ScopeOverrides=${SCOPE_OVERRIDES}; \
    opts.ErrorLog='${ERROR_LOG}'; \
    call_node_ratio_du_per_cu(${DEG_IDX}, opts); \
    fprintf('Finished degree index ${DEG_IDX}\n'); \
catch ME; \
    fprintf(2,'ERROR task ${DEG_IDX}: %s\n', ME.message); \
    exit(1); \
end"
