%COMBINE_BW_HIGHSPY_RESULTS  Build the twelve combined CSVs of the bw_highspy runs (two bandwidth sets x six cases).
%
%   The runs of the launchers scope_A_run_bw_highspy_<set>_*.sh: the nine baseline_comparison methods
%   at the bandwidth sets 'tight' (the link caps of the other families) and 'reduced60' (every link cap
%   at 60% of them; the CPU caps do not change), on the seeds, requests and topologies of the
%   baseline_comparison runs, with the MILP-based methods solved by HiGHS through highspy
%   (algo_bw_highspy.m). Audits and combines each of
%   results/{edge_tight,nearrt_band,nonrt_band}/{du_kpi_cu,no_du_kpi_cu}/bw_highspy_<set> via
%   build_combined_results, writing to
%   combined_results/bw_highspy_<set>/combined_result_bw_highspy_<set>_<policy>_<true|false>.csv
%   ("true"/"false" mirrors the DUkpitoCU column value for that directory).
%
%   Each combined file holds every method and both weight points of its directory, the rows of the
%   *_infeasible.csv files included (exit flag -2, most columns empty), and the column union of the
%   solver-based and solver-free methods. A run in which only some seeds of a method are infeasible
%   leaves both of its files below expectedRows, so the audit fails and nothing is written for that
%   directory.
%
%   Checks after each file:
%     - BWSet is the set in every row, and BWCap_E2/F1/O1/A1 equal its caps in every feasible row
%       (the infeasible rows have no BWCap_* columns);
%     - Solver and SolverVersion in every row, infeasible rows included: "highspy" and
%       highs_version for the MILP-based methods, "none" and "none" for the solver-free ones.
%     A failure means rows of another bandwidth set, solver or HiGHS version in this directory: the
%     combined file just written is deleted and the script stops.
%     - Rows per method and weight point: a warning for any count other than expectedRows, and for
%       any of the nine methods or two weight points that is missing.
%   A directory without result files is skipped with a warning (normal while not every launcher has run).
%
%   Run from anywhere; paths are under the repository root (two levels above this file), or
%   under ssorch_root if that variable is set before the script runs. A rerun of the launchers
%   writes to results/, so the default combines that; to recombine the published per-seed
%   files, set ssorch_root = fullfile(<repository root>, 'data') first.

bw_sets       = ["tight", "reduced60"];
bw_caps       = [300 300 50 50;     % E2, F1, O1, A1 (kbps) of each set, as algo_bw_highspy.m defines them
                 180 180 30 30];
highs_version = "HiGHS-1.12.0";     % SolverVersion of the MILP-based rows

if ~exist('ssorch_root', 'var') || isempty(ssorch_root)
    ssorch_root = fileparts(fileparts(fileparts(mfilename('fullpath'))));
end
results_root = fullfile(ssorch_root, 'results');

file_prefix  = 'result_bw_highspy';
expectedRows = 250;

% The nine methods and two weight points of the launchers (PerfWeightFrac 1/3 and 0.8). The first
% five are solved by HiGHS; the last four are solver-free (baseline_heuristic.m).
methods_expected = ["ssorch", "edge_only", "centralized_only", "self_light", "self_heavy", ...
                    "greedy", "greedy_priority", "random", "greedy_priority_exchange"];
milp_methods     = methods_expected(1:5);
points_expected  = round([1/3, 0.8], 4);

policies  = ["edge_tight", "nearrt_band", "nonrt_band"];
du_kpi_cu = struct('dirname', {'du_kpi_cu', 'no_du_kpi_cu'}, 'flag', {'true', 'false'});

for s = 1:numel(bw_sets)
    bw_set  = char(bw_sets(s));
    family  = ['bw_highspy_' bw_set];   % folder name under each policy directory
    out_root = fullfile(ssorch_root, 'combined_results', family);
    if ~isfolder(out_root)
        mkdir(out_root);
    end

    for p = 1:numel(policies)
        policy = policies(p);
        for d = 1:numel(du_kpi_cu)
            directory = fullfile(results_root, policy, du_kpi_cu(d).dirname, family);
            outfile   = fullfile(out_root, sprintf('combined_result_%s_%s_%s.csv', family, policy, du_kpi_cu(d).flag));

            fprintf('\n=== %s / %s (%s) ===\n', policy, du_kpi_cu(d).dirname, bw_set);
            if isempty(dir(fullfile(directory, [file_prefix '_*.csv'])))
                warning('combine_bw_highspy_results:NoFiles', 'No %s_*.csv files in %s; skipped.', file_prefix, directory);
                continue
            end
            T = build_combined_results(directory, file_prefix, outfile, expectedRows);

            % Bandwidth set and caps of every row
            bad_set  = ~ismember('BWSet', T.Properties.VariableNames) || any(string(T.BWSet) ~= bw_set);
            feas     = T.ExitFlag > 0;
            cap_cols = {'BWCap_E2', 'BWCap_F1', 'BWCap_O1', 'BWCap_A1'};
            bad_cap  = ~all(ismember(cap_cols, T.Properties.VariableNames)) || ...
                       any(any(T{feas, cap_cols} ~= bw_caps(s, :), 2));
            % Solver and HiGHS version of every row
            if all(ismember({'Solver', 'SolverVersion'}, T.Properties.VariableNames))
                is_milp    = ismember(string(T.BaselineMethod), milp_methods);
                want_name  = repmat("none", height(T), 1);
                want_name(is_milp) = "highspy";
                want_ver   = repmat("none", height(T), 1);
                want_ver(is_milp) = highs_version;
                bad_solver = any(string(T.Solver) ~= want_name | string(T.SolverVersion) ~= want_ver);
            else
                bad_solver = true;
            end
            if bad_set || bad_cap || bad_solver
                delete(outfile);
                error('combine_bw_highspy_results:Rows', ...
                    '%s / %s: some row is not of the bandwidth set %s (BWSet or BWCap_*) or not of the expected solver (Solver, SolverVersion %s); %s deleted.', ...
                    policy, du_kpi_cu(d).dirname, bw_set, highs_version, outfile);
            end

            % Rows per method and weight point (PerfWeightFrac tells the points apart)
            methods = string(T.BaselineMethod);
            points  = round(T.PerfWeightFrac, 4);
            counts  = zeros(numel(methods_expected), numel(points_expected));
            for i = 1:numel(methods_expected)
                for j = 1:numel(points_expected)
                    counts(i, j) = nnz(methods == methods_expected(i) & points == points_expected(j));
                end
            end
            fprintf('Rows per method and weight point (PerfWeightFrac = %s):\n', mat2str(points_expected));
            for i = 1:numel(methods_expected)
                fprintf('  %-26s %s\n', methods_expected(i), sprintf('%6d', counts(i, :)));
            end
            unknown = nnz(~ismember(methods, methods_expected) | ~ismember(points, points_expected));
            if any(counts(:) ~= expectedRows) || unknown > 0
                warning('combine_bw_highspy_results:RowCount', ...
                    '%s / %s (%s): some method and weight point has a row count other than %d, or %d row(s) match none (see the list above).', ...
                    policy, du_kpi_cu(d).dirname, bw_set, expectedRows, unknown);
            end
        end
    end
end
