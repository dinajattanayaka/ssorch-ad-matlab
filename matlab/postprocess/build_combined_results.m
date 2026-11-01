function [combined_table, combined_file_summary, audit] = build_combined_results(directory, file_prefix, outfile, expectedRows)
%BUILD_COMBINED_RESULTS  Audit a sweep's CSVs, combine them, and write the result to disk.
%
%   [combined_table, combined_file_summary, audit] = ...
%       BUILD_COMBINED_RESULTS(directory, file_prefix, outfile, expectedRows)
%
%   Runs audit_csvs (row-count / RNG-seed integrity) then combine_metric_samples
%   over the same directory/file_prefix, and writes the combined table to outfile.
%   Errors out before writing if the audit fails (audit.ok is false). audit.ok
%   only reflects the serious checks -- file readability, row counts, RNG-seed
%   presence/distinctness/cross-file coordination -- not informational findings
%   like a missing feasibility column, so a failure here means the batch itself
%   is suspect and the combined file should not be trusted (or written).
%
%   Inputs:
%     directory     char/string   Folder containing this batch's CSVs.
%     file_prefix   char/string   Filename prefix, e.g. 'result_rand_topo_w_dist'.
%     outfile       char/string   Path to write the combined CSV to.
%     expectedRows  double        Forwarded to audit_csvs's 'expectedRows' check;
%                                 pass [] to skip it.
%
%   Outputs:
%     combined_table         table   From combine_metric_samples.
%     combined_file_summary  table   Per-file summary, from combine_metric_samples.
%     audit                  struct  From audit_csvs (row/RNG-seed integrity report).
%
%   Example:
%     build_combined_results( ...
%         fullfile('results','edge_tight','du_kpi_cu','w_dist'), ...
%         'result_rand_topo_w_dist', ...
%         'combined_result_rand_topo_w_dist_edge_tight_du_kpi_cu.csv', ...
%         250);

    audit = audit_csvs(directory, file_prefix, 'expectedRows', expectedRows);
    disp(newline);

    if ~audit.ok
        error('build_combined_results:AuditFailed', ...
            'audit_csvs reported a failed batch for "%s" (prefix "%s") -- see audit.problems for the offending file(s). Not writing %s.', ...
            directory, file_prefix, outfile);
    end

    [combined_table, combined_file_summary] = combine_metric_samples(directory, file_prefix);

    writetable(combined_table, outfile, 'Encoding', 'UTF-8');
    fprintf('[build_combined_results] Wrote %d rows, %d columns to %s\n', ...
        height(combined_table), width(combined_table), outfile);
end
