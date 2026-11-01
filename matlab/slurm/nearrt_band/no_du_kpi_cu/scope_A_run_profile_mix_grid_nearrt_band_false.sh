#!/bin/bash
#SBATCH --job-name=profile_mix_nearrt_band_false_%a
#SBATCH --partition=gen05_skylake
#SBATCH --time=01:00:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=6G
#SBATCH --array=1-66                         # Calculate from MIX_STEP: nPairs=(K+1)(K+2)/2, K=round(1/MIX_STEP)
#SBATCH --output=logs/nearrt_band/no_du_kpi_cu/profile_mix/out_profile_mix_%A_%a.log
#SBATCH --error=logs/nearrt_band/no_du_kpi_cu/profile_mix/error_profile_mix_%A_%a.log

set -euo pipefail

module load matlab/2025b

# Keep MATLAB within your Slurm CPU allocation
export OMP_NUM_THREADS=${SLURM_CPUS_PER_TASK}
export MKL_NUM_THREADS=${SLURM_CPUS_PER_TASK}
export MATLAB_NUM_THREADS=${SLURM_CPUS_PER_TASK}

# -------- paths (relative to the repository root, where sbatch is run) --------
ROOT="${SLURM_SUBMIT_DIR}"   # submit from the repository root
SRC_DIR="${ROOT}/matlab/src"
RESULTS_DIR="${ROOT}/results/nearrt_band/no_du_kpi_cu/profile_mix"
LOGS_DIR="${ROOT}/logs/nearrt_band/no_du_kpi_cu/profile_mix"     # must already exist before sbatch is run -- see --output/--error above
ERROR_LOG="${LOGS_DIR}/error_profile_mix_grid.log"

mkdir -p "${RESULTS_DIR}"   # safe here: only needed once MATLAB runs, unlike LOGS_DIR above

MIX_IDX=${SLURM_ARRAY_TASK_ID}

# -------- explicit knobs --------
# Fixed weight fractions (exact thirds -- pasted as a MATLAB expression below,
# not a decimal literal, so it evaluates to the same bit-exact 1/3 double
# MATLAB itself produces, rather than a hand-typed decimal approximation).
PERF_FRAC="1/3"
CPU_FRAC="1/3"

# Request-profile mix grid controls (triangular lattice over (p1,p2); p3=1-p1-p2)
# MIX_STEP=0.10 -> K=10 -> nPairs=(10+1)(10+2)/2 = 66 → matches --array above.
MIX_STEP=0.10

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
    w = which('call_profile_mix_grid'); \
    fprintf('Using call_profile_mix_grid at: %s\n', w); \
    K = max(1, round(1/${MIX_STEP})); \
    nPairs = (K+1)*(K+2)/2; \
    fprintf('Starting profile-mix sweep: index ${MIX_IDX}/%d | PerfFrac=${PERF_FRAC} CpuFrac=${CPU_FRAC} | MixStep=${MIX_STEP}\n', nPairs); \
    opts = struct(); \
    opts.PerfFrac=${PERF_FRAC}; \
    opts.CpuFrac=${CPU_FRAC}; \
    opts.MixStep=${MIX_STEP}; \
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
    call_profile_mix_grid(${MIX_IDX}, opts); \
    fprintf('Finished mix index ${MIX_IDX}/%d\n', nPairs); \
catch ME; \
    fprintf(2,'ERROR task ${MIX_IDX}: %s\n', ME.message); \
    exit(1); \
end"
