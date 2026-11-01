%COMBINE_BASELINE_COMPARISON_RESULTS  Build the six combined baseline_comparison CSVs, one per policy directory.
%
%   Audits and combines each of results/{edge_tight,nearrt_band,nonrt_band}/
%   {du_kpi_cu,no_du_kpi_cu}/baseline_comparison via build_combined_results, writing to
%   combined_results/baseline_comparison/combined_result_baseline_comparison_<policy>_<true|false>.csv
%   ("true"/"false" mirrors the DUkpitoCU column value for that directory).
%
%   Each combined file holds every method and every weight point run in that directory:
%   BaselineMethod, ReqWeightFrac / PerfWeightFrac / CPUWeightFrac and File identify a row.
%   The rows of the *_infeasible.csv files are included (exit flag -2, most columns empty).
%   The solver-based and the solver-free methods write different column sets (the solver-free
%   ones add Heur* columns, the others Timing_* columns); the union is kept and the gaps stay
%   empty. After each file, the number of rows per method and weight point is printed, and a
%   warning is raised for any count other than expectedRows (an incomplete or repeated run).
%
%   Inherited from combine_metric_samples, as in the other combined files: columns that are empty
%   in every row (ScopeGlobalMode, IssueList) are dropped, and the constant text "3,4" of
%   DeactLevels is read back as the number 34. The baseline analysis uses neither.
%
%   Run from anywhere; paths are under the repository root (two levels above this file), or
%   under ssorch_root if that variable is set before the script runs. A rerun of the launchers
%   writes to results/, so the default combines that; to recombine the published per-seed
%   files, set ssorch_root = fullfile(<repository root>, 'data') first.

if ~exist('ssorch_root', 'var') || isempty(ssorch_root)
    ssorch_root = fileparts(fileparts(fileparts(mfilename('fullpath'))));
end
results_root = fullfile(ssorch_root, 'results');
out_root     = fullfile(ssorch_root, 'combined_results', 'baseline_comparison');
if ~isfolder(out_root)
    mkdir(out_root);
end

file_prefix  = 'result_baseline_comparison';
expectedRows = 250;

policies  = ["edge_tight", "nearrt_band", "nonrt_band"];
du_kpi_cu = struct('dirname', {'du_kpi_cu', 'no_du_kpi_cu'}, 'flag', {'true', 'false'});

for p = 1:numel(policies)
    policy = policies(p);
    for d = 1:numel(du_kpi_cu)
        directory = fullfile(results_root, policy, du_kpi_cu(d).dirname, 'baseline_comparison');
        outfile   = fullfile(out_root, sprintf('combined_result_baseline_comparison_%s_%s.csv', ...
            policy, du_kpi_cu(d).flag));

        fprintf('\n=== %s / %s ===\n', policy, du_kpi_cu(d).dirname);
        T = build_combined_results(directory, file_prefix, outfile, expectedRows);

        % Rows per method and weight point (PerfWeightFrac tells the points apart).
        methods = unique(string(T.BaselineMethod));
        points  = unique(round(T.PerfWeightFrac, 4));
        counts  = zeros(numel(methods), numel(points));
        for i = 1:numel(methods)
            for j = 1:numel(points)
                counts(i, j) = nnz(string(T.BaselineMethod) == methods(i) & round(T.PerfWeightFrac, 4) == points(j));
            end
        end
        fprintf('Rows per method and weight point (PerfWeightFrac = %s):\n', mat2str(points.'));
        for i = 1:numel(methods)
            fprintf('  %-26s %s\n', methods(i), sprintf('%6d', counts(i, :)));
        end
        if any(counts(:) ~= expectedRows)
            warning('combine_baseline_comparison_results:RowCount', ...
                '%s / %s: some method and weight point has a row count other than %d (see the list above).', ...
                policy, du_kpi_cu(d).dirname, expectedRows);
        end
    end
end
