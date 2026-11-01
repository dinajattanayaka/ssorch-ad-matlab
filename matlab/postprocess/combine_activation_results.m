%COMBINE_ACTIVATION_RESULTS  Build the six combined activation CSVs, one per policy directory.
%
%   Audits and combines each of results/{edge_tight,nearrt_band,nonrt_band}/
%   {du_kpi_cu,no_du_kpi_cu}/activation via build_combined_results, writing to
%   combined_results/activation/combined_result_activation_<policy>_<true|false>.csv
%   ("true"/"false" mirrors the DUkpitoCU column value for that directory).
%
%   A task of call_activation is one (Q, weight point, AD-inactive fraction): MaxModelPerNode
%   (8 = no cap), PerfWeightFrac / CPUWeightFrac and DeactFrac identify it, RNGSeed a row. After
%   each file, the rows per task are counted against the 176 tasks of call_activation (Q 1, 2, 3, 8
%   x four weight points x fractions 0 to 1.0): tasks present, tasks with expectedRows rows, and a
%   warning for any other count (an incomplete or repeated run). Missing tasks are normal while not
%   every launcher wave has run. An infeasible solve leaves its task with fewer than expectedRows
%   rows (the engine logs it in a separate *_infeasible.csv), so the audit fails and nothing is
%   written.
%
%   Inherited from combine_metric_samples: columns that are empty in every row are dropped (for
%   example AvgAccuracy_Inactive while only fraction-0 tasks exist), and the constant text "3,4" of
%   DeactLevels is read back as the number 34.
%
%   Run from anywhere; paths are under the repository root (two levels above this file), or
%   under ssorch_root if that variable is set before the script runs. A rerun of the launchers
%   writes to results/, so the default combines that; to recombine the published per-seed
%   files, set ssorch_root = fullfile(<repository root>, 'data') first.

if ~exist('ssorch_root', 'var') || isempty(ssorch_root)
    ssorch_root = fileparts(fileparts(fileparts(mfilename('fullpath'))));
end
results_root = fullfile(ssorch_root, 'results');
out_root     = fullfile(ssorch_root, 'combined_results', 'activation');
if ~isfolder(out_root)
    mkdir(out_root);
end

family       = 'activation';
file_prefix  = 'result_activation';
expectedRows = 250;

% The task grid of call_activation (its defaults)
Qs = [1 2 3 8];
W  = [1/3 1/3; 8/10 1/10; 1/10 1/10; 1/10 8/10];      % [PerfFrac CpuFrac]
Fr = (0:10)/10;
nTasks = numel(Qs) * size(W,1) * numel(Fr);

policies  = ["edge_tight", "nearrt_band", "nonrt_band"];
du_kpi_cu = struct('dirname', {'du_kpi_cu', 'no_du_kpi_cu'}, 'flag', {'true', 'false'});

for p = 1:numel(policies)
    policy = policies(p);
    for d = 1:numel(du_kpi_cu)
        directory = fullfile(results_root, policy, du_kpi_cu(d).dirname, family);
        outfile   = fullfile(out_root, sprintf('combined_result_activation_%s_%s.csv', ...
            policy, du_kpi_cu(d).flag));

        fprintf('\n=== %s / %s ===\n', policy, du_kpi_cu(d).dirname);
        if isempty(dir(fullfile(directory, [file_prefix '_*.csv'])))
            warning('combine_activation_results:NoFiles', 'No %s_*.csv files in %s; skipped.', file_prefix, directory);
            continue
        end
        T = build_combined_results(directory, file_prefix, outfile, expectedRows);

        % Rows per task (Q x weight point x fraction)
        counts  = zeros(numel(Qs), size(W,1), numel(Fr));
        unknown = 0;
        for r = 1:height(T)
            iq = find(Qs == T.MaxModelPerNode(r));
            iw = find(abs(W(:,1) - T.PerfWeightFrac(r)) < 1e-6 & abs(W(:,2) - T.CPUWeightFrac(r)) < 1e-6);
            jf = find(abs(Fr - T.DeactFrac(r)) < 1e-6);
            if isscalar(iq) && isscalar(iw) && isscalar(jf)
                counts(iq, iw, jf) = counts(iq, iw, jf) + 1;
            else
                unknown = unknown + 1;
            end
        end
        fprintf('Tasks present: %d of %d; with %d rows: %d.\n', nnz(counts), nTasks, expectedRows, nnz(counts == expectedRows));
        for iq = 1:numel(Qs)
            cq = counts(iq, :, :);
            fprintf('  Q = %d: %2d of %d tasks present\n', Qs(iq), nnz(cq), numel(cq));
        end
        [iq, iw, jf] = ind2sub(size(counts), find(counts > 0 & counts ~= expectedRows));
        if ~isempty(iq)
            for k = 1:min(10, numel(iq))
                fprintf('  row count %d at Q = %d, weight point %d, fraction %.1f\n', ...
                    counts(iq(k), iw(k), jf(k)), Qs(iq(k)), iw(k), Fr(jf(k)));
            end
            warning('combine_activation_results:RowCount', ...
                '%s / %s: %d task(s) with a row count other than %d (see the list above).', ...
                policy, du_kpi_cu(d).dirname, numel(iq), expectedRows);
        end
        if unknown > 0
            warning('combine_activation_results:UnknownTask', ...
                '%s / %s: %d row(s) match no task of the grid.', policy, du_kpi_cu(d).dirname, unknown);
        end
    end
end
