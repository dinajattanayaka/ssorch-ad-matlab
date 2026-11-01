function [Table, fileSummary, filesMatched] = combine_metric_samples(directory, file_prefix, varargin)
%COMBINE_METRIC_SAMPLES  Read many CSVs and vertically combine them into one table.
%
%   [Table, fileSummary, filesMatched] = COMBINE_METRIC_SAMPLES(directory, file_prefix, Name,Value,...)
%
%   Scans "directory" for CSV files whose names start with file_prefix, reads each file,
%   harmonizes column types, stacks rows, and adds:
%     • File                            : source filename (base name)
%     • SolverVerifierMismatch          : 1 when ExitFlag>0 but IsFeasible==0 (solver
%                                          reported a solution, the independent constraint
%                                          verifier disagreed); 0 when both are known and
%                                          agree; NaN when either column is missing
%     • FileFeasibleCount               : per-file count of IsFeasible==1 (replicated on
%                                          each row from that file)
%     • FileInfeasibleCount             : per-file count of IsFeasible==0
%     • FileUnscoredCount               : per-file count of missing/unreadable IsFeasible
%     • FileSolverVerifierMismatchCount : per-file count of SolverVerifierMismatch==1
%     • FileTotalViolations             : per-file sum of NumViolations (NaN if that
%                                          column is absent from the file)
%
%   Feasibility is read directly from the source "IsFeasible" column -- written by the
%   algo_*.m driver from check_feasibility.m, the independent constraint verifier -- rather
%   than re-derived from the solver's own ExitFlag/ObjectiveValue. The two can disagree
%   (see SolverVerifierMismatch above); IsFeasible is the authoritative one.
%
%   Name-Value options (subset shown; unchanged elsewhere)
%     'Pattern' (""), 'Recursive'(false), 'PreserveVariableNames'(true),
%     'TextType'("string"), 'TreatAsMissing'({'NA','NaN','nan',''}), 'CoerceNumeric'(true),
%     'UnionColumns'(true), 'AddSourceColumn'(true), 'AddRowID'(false),
%     'DropAllMissing'(true), 'SortBy'([]), 'Verbose'(true)

% ------------------ Parse options ------------------
ip = inputParser; ip.CaseSensitive = false;
addRequired(ip,'directory',@(s) ischar(s) || isstring(s));
addRequired(ip,'file_prefix',@(s) ischar(s) || isstring(s));

addParameter(ip,'Pattern',"",@(s) ischar(s) || isstring(s));
addParameter(ip,'Recursive',false,@(b) islogical(b) && isscalar(b));
addParameter(ip,'PreserveVariableNames',true,@(b) islogical(b) && isscalar(b));
addParameter(ip,'TextType',"string",@(s) any(strcmpi(string(s),["string","char"])));
addParameter(ip,'TreatAsMissing',{'NA','NaN','nan',''},@(c) iscell(c) || isstring(c));
addParameter(ip,'CoerceNumeric',true,@(b) islogical(b) && isscalar(b));
addParameter(ip,'UnionColumns',true,@(b) islogical(b) && isscalar(b));
addParameter(ip,'AddSourceColumn',true,@(b) islogical(b) && isscalar(b));
addParameter(ip,'AddRowID',false,@(b) islogical(b) && isscalar(b));
addParameter(ip,'DropAllMissing',true,@(b) islogical(b) && isscalar(b));
addParameter(ip,'SortBy',[],@(s) isempty(s) || isstring(s) || iscellstr(s));
addParameter(ip,'Verbose',true,@(b) islogical(b) && isscalar(b));

parse(ip,directory,file_prefix,varargin{:});
P = ip.Results;

directory  = string(directory);
filePrefix = string(file_prefix);

% ------------------ Find candidate files ------------------
if strlength(P.Pattern) > 0
    patt = string(P.Pattern);
else
    patt = filePrefix + "*.csv";
end

if P.Recursive
    fileList = dir(fullfile(directory, "**", patt));
else
    fileList = dir(fullfile(directory, patt));
end
fileList = fileList(~[fileList.isdir]);
filesMatched = string(arrayfun(@(d) fullfile(string(d.folder), string(d.name)), fileList, 'UniformOutput', false));
if isempty(filesMatched)
    warning('combine_metric_samples:NoFiles','No CSV files matched pattern: %s', fullfile(directory, patt));
    Table = table(); fileSummary = table(); return;
end

if P.Verbose
    fprintf('[combine_metric_samples] Matched %d file(s).\n', numel(filesMatched));
end

% ------------------ Read each file → harmonize → annotate ------------------
tables = cell(1, numel(filesMatched));
summ   = cell(1, numel(filesMatched));  % per-file summary rows

for k = 1:numel(filesMatched)
    fpath = filesMatched(k);
    try
        % ==== FIX 1: Make reading tolerant across MATLAB versions ====
        % Avoid setvaropts('WhitespaceRule','...') and 'Type' which break in some releases.
        % Prefer a simple path: detectImportOptions (names preserved) + readtable with TextType.
        try
            opts = detectImportOptions(fpath, 'PreserveVariableNames', P.PreserveVariableNames);
            % Best-effort missing tokens; if unsupported in this release, ignore.
            try
                opts = setvaropts(opts, opts.VariableNames, 'TreatAsMissing', cellstr(string(P.TreatAsMissing)));
            catch, end
            t = readtable(fpath, opts, 'TextType', char(P.TextType));
        catch
            % Fallback: readtable directly with basic switches
            t = readtable(fpath, 'PreserveVariableNames', P.PreserveVariableNames, ...
                                 'TextType', char(P.TextType));
        end
    catch ME
        warning('combine_metric_samples:ReadFailed','Failed to read "%s": %s', fpath, ME.message);
        t = table();
    end

    if ~istable(t), t = table(); end

    % Normalize column classes:
    t = normalize_column_types(t);

    % Optional numeric coercion
    if P.CoerceNumeric
        t = coerce_numeric_strings(t);
    end

    % Add source file column (base name)
    if P.AddSourceColumn
        [~, base, ext] = fileparts(fpath);
        t.File = repmat(string(base + ext), height(t), 1);
    end

    % Solver-vs-verifier diagnostic (adds SolverVerifierMismatch column)
    t = add_feasibility_diagnostics(t);

    % Per-file counts, read from the source IsFeasible column (not re-derived)
    vn = string(t.Properties.VariableNames);
    if ismember("IsFeasible", vn)
        Feas = t.IsFeasible;
        if ~isnumeric(Feas), Feas = str2double(string(Feas)); end
    else
        Feas = nan(height(t), 1);
    end
    nRows = height(t);
    nOk   = sum(Feas == 1, 'omitnan');
    nBad  = sum(Feas == 0, 'omitnan');
    nUnk  = sum(isnan(Feas));
    nMismatch = sum(t.SolverVerifierMismatch == 1, 'omitnan');

    if ismember("NumViolations", vn)
        NV = t.NumViolations;
        if ~isnumeric(NV), NV = str2double(string(NV)); end
        if any(isfinite(NV))
            totalViol = sum(NV, 'omitnan');
        else
            % Column present but nothing usable in it (e.g. every value NaN) --
            % sum(...,'omitnan') would silently read as a verified 0 otherwise.
            totalViol = NaN;
        end
    else
        totalViol = NaN;
    end

    t.FileFeasibleCount               = repmat(double(nOk),       nRows, 1);
    t.FileInfeasibleCount             = repmat(double(nBad),      nRows, 1);
    t.FileUnscoredCount               = repmat(double(nUnk),      nRows, 1);
    t.FileSolverVerifierMismatchCount = repmat(double(nMismatch), nRows, 1);
    t.FileTotalViolations             = repmat(double(totalViol), nRows, 1);

    sRow = table( string(base + ext), double(nRows), double(nOk), double(nBad), double(nUnk), ...
        double(nMismatch), double(totalViol), ...
        'VariableNames', {'File','Rows','FeasibleCount','InfeasibleCount','UnscoredCount', ...
                           'SolverVerifierMismatchCount','TotalViolations'} );
    summ{k}   = sRow;
    tables{k} = t;

    if P.Verbose
        fprintf('  • %s  rows=%d  feasible=%d  infeasible=%d  unknown=%d  mismatch=%d  violations=%g\n', ...
            base+ext, nRows, nOk, nBad, nUnk, nMismatch, totalViol);
    end
end

% Bail out if everything ended up empty
if all(cellfun(@isempty, tables))
    error('combine_metric_samples:AllEmpty','All matched files were empty or failed to read.');
end

% ------------------ Combine across files ------------------
if P.UnionColumns
    % ==== FIX 2: robust union of var names (avoid comma-separated list) ====
    varLists = cellfun(@(tt) string(tt.Properties.VariableNames), tables, 'UniformOutput', false);
    allVars  = unique([varLists{:}], 'stable');
    for k = 1:numel(tables)
        tables{k} = align_to_schema(tables{k}, allVars);
    end
else
    varsCell  = cellfun(@(tt) string(tt.Properties.VariableNames), tables, 'UniformOutput', false);
    interVars = varsCell{1};
    for k = 2:numel(varsCell)
        interVars = intersect(interVars, varsCell{k}, 'stable');
    end
    for k = 1:numel(tables)
        tables{k} = tables{k}(:, interVars);
    end
end

% Stack
if isempty(tables)
    Table = table();
else
    Table = vertcat(tables{:});
end

% Optional RowID
if P.AddRowID
    Table.RowID = (1:height(Table)).';
end

% Optional: drop all-missing columns
if P.DropAllMissing && ~isempty(Table)
    keep = true(1, width(Table));
    for j = 1:width(Table)
        v = Table.(j);
        if isnumeric(v)
            keep(j) = any(isfinite(v));
        elseif isstring(v)
            % "" (not <missing>) is how align_to_schema pads a column a file
            % never had; genuine empty cells already became <missing> at read
            % time via TreatAsMissing, so both count as "no data" here.
            keep(j) = any(~ismissing(v) & v ~= "");
        else
            keep(j) = true;
        end
    end
    Table = Table(:, keep);
end

% Optional sort
if ~isempty(P.SortBy) && ~isempty(Table)
    sortCols = string(P.SortBy(:).');
    sortCols = sortCols(ismember(sortCols, string(Table.Properties.VariableNames)));
    if ~isempty(sortCols)
        Table = sortrows(Table, cellstr(sortCols));
    end
end

% File-level summary table
if ~isempty(summ)
    fileSummary = vertcat(summ{:});
else
    fileSummary = table();
end

if P.Verbose
    fprintf('[combine_metric_samples] Combined rows: %d  |  columns: %d\n', height(Table), width(Table));
end

end % ==== main ====


% ========================= Helpers (unchanged) =========================

function t = normalize_column_types(t)
    if isempty(t), return; end
    for j = 1:width(t)
        v = t.(j);
        if iscellstr(v) || ischar(v)
            t.(j) = string(v);
        elseif isstring(v)
            % leave as string
        elseif iscategorical(v)
            t.(j) = string(v);
        elseif islogical(v) || isnumeric(v)
            t.(j) = double(v);
        else
            try, t.(j) = string(v); catch, end
        end
    end
end

function t = coerce_numeric_strings(t)
    if isempty(t), return; end
    thr = 0.95;
    for j = 1:width(t)
        v = t.(j);
        if isstring(v)
            msk = ~ismissing(v);
            if any(msk)
                x = str2double(v(msk));
                ok = isfinite(x);
                if nnz(ok) >= thr * nnz(msk)
                    vv = nan(height(t),1);
                    vv(msk) = str2double(v(msk));
                    t.(j) = vv;
                end
            end
        end
    end
end

function t = add_feasibility_diagnostics(t)
    vn = string(t.Properties.VariableNames);
    hasIsFeasible = ismember("IsFeasible", vn);
    hasExit       = ismember("ExitFlag", vn);

    n = height(t);

    if hasIsFeasible
        IF = t.IsFeasible; if ~isnumeric(IF), IF = str2double(string(IF)); end
    else
        IF = nan(n,1);
    end

    if hasExit
        EF = t.ExitFlag; if ~isnumeric(EF), EF = str2double(string(EF)); end
    else
        EF = nan(n,1);
    end

    % Flags the one thing IsFeasible alone can't distinguish: the solver
    % claiming success (ExitFlag>0) while the independent verifier
    % (check_feasibility.m, via IsFeasible) disagrees -- as opposed to a
    % flat solver failure, which check_feasibility.m's own per-node coverage
    % requirement already fails on solve_milp.m's all-zero fallback solution
    % (nothing placed means nothing covers anything), so that case already
    % reads as IsFeasible==0 without needing ExitFlag at all.
    mismatch = nan(n,1);
    known = isfinite(EF) & isfinite(IF);
    mismatch(known) = double((EF(known) > 0) & (IF(known) == 0));

    t.SolverVerifierMismatch = mismatch;
end

function t = align_to_schema(t, allVars)
    cur = string(t.Properties.VariableNames);
    needAdd = setdiff(allVars, cur, 'stable');
    for v = needAdd(:).'
        if v == "File"
            t.(char(v)) = strings(height(t),1);
        else
            t.(char(v)) = nan(height(t),1);
        end
    end
    t = t(:, cellstr(allVars));
end
