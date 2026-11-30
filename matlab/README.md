# MATLAB code

## src

- `call_*.m`: the drivers. A driver runs one task of a family over the seeds and writes its result CSV. `call_activation` and `call_multimodel` print their task tables with `"list"`.
- `algo_*.m`: one run per seed. A run builds the instance, solves it and computes the metrics. `algo_additional_formulation_parts.m` serves both `call_activation` and `call_multimodel`.
- `solve_milp.m` builds and solves the MILP. `solve_milp_highspy.m` builds the same MILP for Appendix D and solves it with HiGHS 1.12.0 through `highs_solve.py`. `check_feasibility.m` checks every solution against the constraints, independently of the solver.
- `configure_detection_policy.m` sets the model catalog, the latency policy and the request profiles.
- `build_kpi_*.m`, `make_kpi_config.m` and `get_sec_coverage.m` decide which KPMs a host can use and which nodes a model can cover. The KPM catalog of Appendix B is in `build_kpi_registry.m`.
- `generate_*.m`, `select_*.m`, `make_scope_config.m`, `pick_scope.m` and `build_hierarchy_index.m` create the topology, the requests, their scopes and the AD-inactive nodes.
- `baseline_*.m`: the baselines of Appendices C and D.
- `calculate_satisfaction_rates.m` and `safe_append_table_csv.m` compute the request metrics and append the rows to the CSVs.
- `seeds_2025_09_22.mat`: the seed list. The drivers use the first `NumRuns` values of its `seeds` field (250 in the paper).

## postprocess

The `combine_*_results.m` scripts check the result CSVs of a family and combine them into one CSV per case. By default, they read `results/` and write `combined_results/` under the repository root. To combine the published results, set `ssorch_root = '<repository root>/data'` before running a script.

## slurm

There is one launcher per case and family, in `slurm/<policy>/<du_kpi_cu|no_du_kpi_cu>/`. Each launcher sets the options of its case and runs the tasks of its family as a job array. Change the partition and the MATLAB module to match your cluster. In the `bw_highspy` launchers, also change `SOLVER_PYTHON` if `.venv` is not in the repository root.
