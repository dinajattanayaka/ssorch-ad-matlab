%COMBINE_NODE_RATIO_DU_PER_CU_RESULTS  Build the six combined node_ratio_du_per_cu CSVs, one per policy directory.
%
%   Audits and combines each of results/{edge_tight,nearrt_band,nonrt_band}/
%   {du_kpi_cu,no_du_kpi_cu}/node_ratio_du_per_cu via build_combined_results, writing to
%   combined_results/node_ratio_du_per_cu/combined_result_node_ratio_du_per_cu_<policy>_<true|false>.csv
%   ("true"/"false" mirrors the DUkpitoCU column value for that directory).
%
%   Run from anywhere; paths are under the repository root (two levels above this file), or
%   under ssorch_root if that variable is set before the script runs. A rerun of the launchers
%   writes to results/, so the default combines that; to recombine the published per-seed
%   files, set ssorch_root = fullfile(<repository root>, 'data') first.

if ~exist('ssorch_root', 'var') || isempty(ssorch_root)
    ssorch_root = fileparts(fileparts(fileparts(mfilename('fullpath'))));
end
results_root = fullfile(ssorch_root, 'results');
out_root     = fullfile(ssorch_root, 'combined_results', 'node_ratio_du_per_cu');
if ~isfolder(out_root)
    mkdir(out_root);
end

file_prefix  = 'result_node_ratio_du_per_cu';
expectedRows = 50;

policies  = ["edge_tight", "nearrt_band", "nonrt_band"];
du_kpi_cu = struct('dirname', {'du_kpi_cu', 'no_du_kpi_cu'}, 'flag', {'true', 'false'});

for p = 1:numel(policies)
    policy = policies(p);
    for d = 1:numel(du_kpi_cu)
        directory = fullfile(results_root, policy, du_kpi_cu(d).dirname, 'node_ratio_du_per_cu');
        outfile   = fullfile(out_root, sprintf('combined_result_node_ratio_du_per_cu_%s_%s.csv', ...
            policy, du_kpi_cu(d).flag));

        fprintf('\n=== %s / %s ===\n', policy, du_kpi_cu(d).dirname);
        build_combined_results(directory, file_prefix, outfile, expectedRows);
    end
end
