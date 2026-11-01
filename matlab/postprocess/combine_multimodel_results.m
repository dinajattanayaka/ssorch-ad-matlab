%COMBINE_MULTIMODEL_RESULTS  Build the six combined multimodel CSVs, one per policy directory.
%
%   Audits and combines each of results/{edge_tight,nearrt_band,nonrt_band}/
%   {du_kpi_cu,no_du_kpi_cu}/multimodel via build_combined_results, writing to
%   combined_results/multimodel/combined_result_multimodel_<policy>_<true|false>.csv
%   ("true"/"false" mirrors the DUkpitoCU column value for that directory).
%
%   A task of call_multimodel is one (Q, weight-sweep grid point): MaxModelPerNode (8 = no cap)
%   and PerfWeightFrac / CPUWeightFrac identify it, RNGSeed a row; all nodes are AD-active. After
%   each file, the rows per task are counted against the 132 tasks of call_multimodel (Q 2 and 8
%   x the 66 grid points of step 0.1): tasks present, tasks with expectedRows rows, and a warning
%   for any other count (an incomplete or repeated run). Missing tasks are normal while not every
%   launcher wave has run. An infeasible solve leaves its task with fewer than expectedRows rows
%   (the engine logs it in a separate *_infeasible.csv), so the audit fails and nothing is
%   written.
%
%   Inherited from combine_metric_samples: columns that are empty in every row are dropped (here
%   InactiveNodeIds and the AD-inactive averages, since no node is AD-inactive), and the constant
%   text "3,4" of DeactLevels is read back as the number 34.
%
%   Run from anywhere; paths are under the repository root (two levels above this file), or
%   under ssorch_root if that variable is set before the script runs. A rerun of the launchers
%   writes to results/, so the default combines that; to recombine the published per-seed
%   files, set ssorch_root = fullfile(<repository root>, 'data') first.

if ~exist('ssorch_root', 'var') || isempty(ssorch_root)
    ssorch_root = fileparts(fileparts(fileparts(mfilename('fullpath'))));
end
results_root = fullfile(ssorch_root, 'results');
out_root     = fullfile(ssorch_root, 'combined_results', 'multimodel');
if ~isfolder(out_root)
    mkdir(out_root);
end

family       = 'multimodel';
file_prefix  = 'result_multimodel';
expectedRows = 250;

% The task grid of call_multimodel (its defaults; same lattice as call_rand_topo_w_dist.m)
Qs = [2 8];
K  = 10;
[iPerf, iCPU] = ndgrid(0:K, 0:K);
mask  = (iPerf + iCPU) <= K;
pairs = sortrows([iPerf(mask), iCPU(mask)] / K, [-1, +2]);      % [perf, cpu]
nTasks = numel(Qs) * size(pairs,1);

policies  = ["edge_tight", "nearrt_band", "nonrt_band"];
du_kpi_cu = struct('dirname', {'du_kpi_cu', 'no_du_kpi_cu'}, 'flag', {'true', 'false'});

for p = 1:numel(policies)
    policy = policies(p);
    for d = 1:numel(du_kpi_cu)
        directory = fullfile(results_root, policy, du_kpi_cu(d).dirname, family);
        outfile   = fullfile(out_root, sprintf('combined_result_multimodel_%s_%s.csv', ...
            policy, du_kpi_cu(d).flag));

        fprintf('\n=== %s / %s ===\n', policy, du_kpi_cu(d).dirname);
        if isempty(dir(fullfile(directory, [file_prefix '_*.csv'])))
            warning('combine_multimodel_results:NoFiles', 'No %s_*.csv files in %s; skipped.', file_prefix, directory);
            continue
        end
        T = build_combined_results(directory, file_prefix, outfile, expectedRows);

        % Rows per task (Q x grid point)
        counts  = zeros(numel(Qs), size(pairs,1));
        unknown = 0;
        for r = 1:height(T)
            iq = find(Qs == T.MaxModelPerNode(r));
            k  = find(abs(pairs(:,1) - T.PerfWeightFrac(r)) < 1e-6 & abs(pairs(:,2) - T.CPUWeightFrac(r)) < 1e-6);
            if isscalar(iq) && isscalar(k)
                counts(iq, k) = counts(iq, k) + 1;
            else
                unknown = unknown + 1;
            end
        end
        fprintf('Tasks present: %d of %d; with %d rows: %d.\n', nnz(counts), nTasks, expectedRows, nnz(counts == expectedRows));
        for iq = 1:numel(Qs)
            fprintf('  Q = %d: %2d of %d grid points present\n', Qs(iq), nnz(counts(iq, :)), size(pairs,1));
        end
        [iq, k] = find(counts > 0 & counts ~= expectedRows);
        if ~isempty(iq)
            for j = 1:min(10, numel(iq))
                fprintf('  row count %d at Q = %d, grid point %d (perf %.1f, cpu %.1f)\n', ...
                    counts(iq(j), k(j)), Qs(iq(j)), k(j), pairs(k(j),1), pairs(k(j),2));
            end
            warning('combine_multimodel_results:RowCount', ...
                '%s / %s: %d task(s) with a row count other than %d (see the list above).', ...
                policy, du_kpi_cu(d).dirname, numel(iq), expectedRows);
        end
        if unknown > 0
            warning('combine_multimodel_results:UnknownTask', ...
                '%s / %s: %d row(s) match no task of the grid.', policy, du_kpi_cu(d).dirname, unknown);
        end
    end
end
