# SSOrch: Intelligent and Adaptive Security Service Orchestrator for O-RAN

SSOrch places anomaly detection (AD) models on the nodes of an O-RAN network. The placement is a mixed-integer linear program (MILP), solved with MATLAB `intlinprog`. In Appendix D, we solve it with HiGHS 1.12.0 through its Python interface (`highspy`). This repository holds the simulation code, the results of every seed, and the notebooks that produce the figures of the paper.

## Structure

- `analysis/`: Jupyter notebooks and the `viz` plotting package.
- `data/results/`: The result CSVs of every seed, as written by the simulations.
- `data/combined_results/`: One combined CSV per case and family. The notebooks read these files.
- `logs/`: SLURM logs of a rerun.
- `matlab/`: The simulation code, see [matlab/README.md](matlab/README.md).
- `plots/`: The figures written by the notebooks.

## Cases and families

The folder names differ from the names in the paper.

| Folder | Paper |
|---|---|
| `edge_tight/du_kpi_cu` | edge_true |
| `edge_tight/no_du_kpi_cu` | edge_false |
| `nearrt_band/du_kpi_cu` | nearRT_true |
| `nearrt_band/no_du_kpi_cu` | nearRT_false |
| `nonrt_band/du_kpi_cu` | nonRT_true |
| `nonrt_band/no_du_kpi_cu` | nonRT_false |

| Family | Paper | Notebook |
|---|---|---|
| `w_dist` | Weight sweep (Section 5) | `selected_w_dist.ipynb` |
| `profile_mix` | Profile-mix sweep (Section 5) | `selected_profile_mix.ipynb` |
| `node_ratio_du_per_cu` | DU-per-CU sweep (Section 5) | `selected_du_per_cu.ipynb` |
| `baseline_comparison` | Appendix C | `selected_baseline_comparison.ipynb` |
| `bw_highspy_tight` | 100% bandwidth budget (Appendix D) | `selected_bandwidth.ipynb` |
| `bw_highspy_reduced60` | 60% bandwidth budget (Appendix D) | `selected_bandwidth.ipynb` |
| `multimodel` | Appendix E | `selected_activation_multimodel.ipynb` |
| `activation` | Appendix F | `selected_activation_multimodel.ipynb` |

## Requirements

- MATLAB R2025b with the Optimization Toolbox. We did not test older versions.
- Python 3.12 for the notebooks and for the HiGHS solver of Appendix D:

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt
jupyter lab
```

## Running

On a SLURM cluster, submit a launcher from the repository root. This runs the first task of the AD-inactive family in edge_true:

```bash
sbatch --array=1 matlab/slurm/edge_tight/du_kpi_cu/scope_A_run_activation_edge_tight_true.sh
```

Without SLURM, call a driver in MATLAB. The result CSV is written to the current folder:

```matlab
addpath('<repository root>/matlab/src')
call_activation("list")                      % prints the 176 tasks
call_activation(1, struct('NumRuns', 2))     % task 1 with the first two seeds
```

The drivers append rows to the result CSVs. Hence, run each task once, or delete its CSV first.

For Appendix D, the `bw_highspy` launchers run HiGHS with the Python of `.venv` in the repository root, so create `.venv` on the cluster as well. `call_bw_highspy` needs this Python as its option `SolverPython`. The launchers and the driver stop before the first seed if this Python does not have `highspy` 1.12.0.

## Citation and license

The code and the data are archived on Zenodo at [10.5281/zenodo.23858691](https://doi.org/10.5281/zenodo.23858691).

The paper is under review at *Computer Networks* (Elsevier). If you use this code or data in a publication, please contact Dinaj Attanayaka (dinaj.attanayaka@vtt.fi).

The code in `matlab/` and `analysis/` is under the MIT License (see [LICENSE](LICENSE)). The data in `data/` and the figures in `plots/` are under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
