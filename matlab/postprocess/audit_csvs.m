function audit = audit_csvs(directory, file_prefix, varargin)
%AUDIT_CSVS  Audit a folder of sweep CSVs for row health and RNGSeed integrity.
%
%   AUDIT = AUDIT_CSVS(DIRECTORY, FILE_PREFIX, Name,Value,...)
%   scans DIRECTORY for CSVs named like:
%       fullfile(DIRECTORY, sprintf('%s_*.csv', FILE_PREFIX))
%   and for each file:
%     • Reads the table (robustly; read errors are caught & flagged)
%     • Computes row stats (TotalRows, InfeasibleRows, ValidRows) using the
%       source IsFeasible column (from check_feasibility.m, the independent
%       constraint verifier), if present
%     • Checks RNGSeed presence & distinctness (per file)
%     • Compares RNGSeed sequences & multisets across files (pairwise and vs first) --
%       always over every drawn seed regardless of that row's feasibility, since task
%       setup (which seeds got consumed) is independent of whether the resulting MILP
%       instance happened to solve feasibly
%
%   Returns a struct with:
%     .files         string[]   basenames (sorted)
%     .fullpaths     string[]   full paths
%     .fileStats     table      per-file row & RNG stats
%     .rngSummary    table      comparisons vs the first file with RNG data
%     .pairwise      struct     .sameOrder, .sameMultiset (n×n logical) + labels
%     .problems      table      per-file issue count/list + bitmask
%     .ok            logical    overall pass/fail per policy (see options)
%
%   Name–Value options (all optional):
%     'filePattern'            string   Override glob (default: FILE_PREFIX + '_*.csv')
%     'expectedRows'           double   Warn/flag when TotalRows < expectedRows
%     'rngCol'                 string   RNG seed column name (default "RNGSeed")
%     'feasibilityCol'         string   Feasibility column name (default "IsFeasible")
%     'useValidRowsForDistinct' logical Per-file distinctness uses feasible rows only
%                                       (default true); the cross-file comparison always
%                                       uses every drawn seed, unaffected by this option
%     'requireSameMultiset'    logical  Overall OK requires same RNG multiset across files (default true)
%     'requireSameOrder'       logical  Overall OK also requires same RNG order (default false)
%     'requireNoInfeasible'    logical  Overall OK requires 0 infeasible rows (default false)
%     'verbose'                logical  Print summary tables (default true)
%
%   Notes:
%     • If the feasibility column is absent, all rows are treated feasible and
%       FeasibilityChecked=false is recorded.
%     • Missing RNG seeds are counted and excluded from distinctness/equality checks.
%     • “Same multiset/order vs FIRST” compares only files with RNG seeds.
%
%   Example:
%     audit = audit_csvs("out", "result_rand_topo_w_dist", ...
%                        'expectedRows', 50, ...
%                        'requireSameMultiset', true, ...
%                        'rngCol', "RNGSeed");

% ------------------------------- Options ------------------------------------- %
arguments
    directory   {mustBeTextScalar}
    file_prefix {mustBeTextScalar}
end
arguments (Repeating)
    varargin
end

ip = inputParser; ip.KeepUnmatched = false;
addParameter(ip,'filePattern', "", @isTextScalar);
addParameter(ip,'expectedRows', [], @(x) isempty(x) || (isscalar(x) && isnumeric(x) && x>=0));
addParameter(ip,'rngCol', "RNGSeed", @isTextScalar);
addParameter(ip,'feasibilityCol', "IsFeasible", @isTextScalar);
addParameter(ip,'useValidRowsForDistinct', true, @(x) islogical(x) && isscalar(x));
addParameter(ip,'requireSameMultiset', true, @(x) islogical(x) && isscalar(x));
addParameter(ip,'requireSameOrder', false, @(x) islogical(x) && isscalar(x));
addParameter(ip,'requireNoInfeasible', false, @(x) islogical(x) && isscalar(x));
addParameter(ip,'verbose', true, @(x) islogical(x) && isscalar(x));
parse(ip, varargin{:});
opt = ip.Results;

% File discovery (no paramName; just prefix or explicit pattern)
if strlength(opt.filePattern) > 0
    pattern = fullfile(string(directory), string(opt.filePattern));
else
    pattern = fullfile(string(directory), sprintf('%s_*.csv', string(file_prefix)));
end

fs = dir(pattern);
if isempty(fs)
    error('audit_csvs:NoFiles', 'No CSV files matched pattern: %s', pattern);
end
[~,ord] = sort({fs.name}); fs = fs(ord);

% ------------------------------ Per-file pass -------------------------------- %
n = numel(fs);
files     = strings(n,1);
fullpaths = strings(n,1);

% Prealloc per-file stats
ReadOK              = false(n,1);
TotalRows           = NaN(n,1);
FeasibilityChecked  = false(n,1);
InfeasibleRows      = NaN(n,1);
ValidRows           = NaN(n,1);
ExpectedRowsCol     = repmat(maybe2double(opt.expectedRows), n, 1);
ExpectedRowsOK      = true(n,1);
HasRNGSeed          = false(n,1);
ConsideredRows      = NaN(n,1);
MissingSeedCount    = NaN(n,1);
UniqueSeedCount     = NaN(n,1);
HasDuplicates       = false(n,1);
DistinctOK          = false(n,1);

% For cross-file RNG checks
seedSeq   = cell(n,1);  % considered, non-missing (as string)
seedCount = cell(n,1);  % containers.Map per file

% Issue tracking (bitmask + list)
IssueBits = zeros(n,1,'uint32');
IssueList = strings(n,1);

% Issue bit codes (powers of two in comments)
ISS = struct( ...
    'ReadError',                1, ...   % 2^0
    'FewRows',                  2, ...   % 2^1
    'MissingFeasCols',          4, ...   % 2^2
    'HasInfeasible',            8, ...   % 2^3
    'NoRNGSeedCol',            16, ...   % 2^4
    'MissingSeeds',            32, ...   % 2^5
    'DuplicateSeeds',          64, ...   % 2^6
    'DistinctNotOK',          128, ...   % 2^7
    'BadAgainstFirst_Order',  256, ...   % 2^8
    'BadAgainstFirst_Multi',  512  ...   % 2^9
);

for i = 1:n
    files(i)     = string(fs(i).name);
    fullpaths(i) = string(fullfile(fs(i).folder, fs(i).name));

    % -- Read table robustly
    try
        T = readtable(fullpaths(i), 'TextType','string');
        ReadOK(i) = true;
    catch ME
        ReadOK(i) = false;
        [IssueBits(i), IssueList(i)] = addIssue(IssueBits(i), IssueList(i), ISS.ReadError, ...
            sprintf('ReadError: %s', ME.message));
        % Skip further checks for this file
        seedSeq{i}   = strings(0,1);
        seedCount{i} = containers.Map('KeyType','char','ValueType','double');
        continue
    end

    % -- Row counts
    TotalRows(i) = height(T);

    % -- Feasibility mask, from the source IsFeasible column (check_feasibility.m's
    % independent verifier result) rather than the solver's own ExitFlag/ObjectiveValue
    feasMask = true(height(T),1);
    hasFeasCol = ismember(string(opt.feasibilityCol), string(T.Properties.VariableNames));
    if hasFeasCol
        FeasibilityChecked(i) = true;
        IF = T.(opt.feasibilityCol);
        if ~isnumeric(IF), IF = str2double(string(IF)); end
        feasMask = (IF == 1);   % NaN/other values correctly fall through to "not feasible"
    else
        FeasibilityChecked(i) = false;
        [IssueBits(i), IssueList(i)] = addIssue(IssueBits(i), IssueList(i), ISS.MissingFeasCols, ...
            sprintf('Feasibility column "%s" missing; treating all rows as feasible', string(opt.feasibilityCol)));
    end

    InfeasibleRows(i) = TotalRows(i) - nnz(feasMask);
    ValidRows(i)      = nnz(feasMask);

    if opt.requireNoInfeasible && InfeasibleRows(i) > 0
        [IssueBits(i), IssueList(i)] = addIssue(IssueBits(i), IssueList(i), ISS.HasInfeasible, ...
            sprintf('HasInfeasible: %d', InfeasibleRows(i)));
    end

    % -- ExpectedRows check
    if ~isempty(opt.expectedRows)
        ExpectedRowsOK(i) = (TotalRows(i) >= opt.expectedRows);
        if ~ExpectedRowsOK(i)
            [IssueBits(i), IssueList(i)] = addIssue(IssueBits(i), IssueList(i), ISS.FewRows, ...
                sprintf('FewRows: %d < expected %d', TotalRows(i), opt.expectedRows));
        end
    else
        ExpectedRowsOK(i) = true;
    end

    % -- RNGSeed presence
    hasSeed = ismember(string(opt.rngCol), string(T.Properties.VariableNames));
    HasRNGSeed(i) = hasSeed;
    if ~hasSeed
        [IssueBits(i), IssueList(i)] = addIssue(IssueBits(i), IssueList(i), ISS.NoRNGSeedCol, ...
            sprintf('No RNGSeed column "%s"', string(opt.rngCol)));
        seedSeq{i}   = strings(0,1);
        seedCount{i} = containers.Map('KeyType','char','ValueType','double');
        continue
    end

    % -- Pick rows considered for PER-FILE distinctness (valid rows only, by default)
    if opt.useValidRowsForDistinct && FeasibilityChecked(i)
        considerMask = feasMask;
    else
        considerMask = true(height(T),1);
    end
    ConsideredRows(i) = nnz(considerMask);

    % -- Extract/normalize seeds (every row; feasibility is applied below, per use)
    col = T.(opt.rngCol);
    if isnumeric(col)
        sAll = string(col(:));          missMaskAll = isnan(col(:));
    else
        sAll = string(col(:));          missMaskAll = ismissing(sAll) | (strlength(sAll)==0);
    end

    % Per-file distinctness: honors useValidRowsForDistinct
    sConsidered = sAll(considerMask);
    missCons    = missMaskAll(considerMask);

    MissingSeedCount(i) = nnz(missCons);

    sClean = sConsidered(~missCons);

    UniqueSeedCount(i) = numel(unique(sClean));
    HasDuplicates(i)   = UniqueSeedCount(i) < numel(sClean);
    DistinctOK(i)      = (UniqueSeedCount(i) == numel(sClean));

    if MissingSeedCount(i) > 0
        [IssueBits(i), IssueList(i)] = addIssue(IssueBits(i), IssueList(i), ISS.MissingSeeds, ...
            sprintf('MissingSeeds: %d', MissingSeedCount(i)));
    end
    if HasDuplicates(i)
        [IssueBits(i), IssueList(i)] = addIssue(IssueBits(i), IssueList(i), ISS.DuplicateSeeds, 'Duplicate RNGSeed values');
    end
    if ~DistinctOK(i)
        [IssueBits(i), IssueList(i)] = addIssue(IssueBits(i), IssueList(i), ISS.DistinctNotOK, 'DistinctOK=false');
    end

    % Cross-file comparison: always every drawn seed, regardless of that row's
    % feasibility -- otherwise a file with one legitimately-infeasible row looks
    % "different" from a fully-feasible reference file purely because feasibility
    % filtering drops a different seed, not because seed allocation actually differs.
    seedSeq{i}   = sAll(~missMaskAll);
    seedCount{i} = multisetCount(sAll(~missMaskAll));
end

% ------------------------ Cross-file RNG comparisons -------------------------- %
sameOrder    = false(n);   % pairwise: default false unless both sides OK
sameMultiset = false(n);
for ii = 1:n
    for jj = 1:n
        if ReadOK(ii) && ReadOK(jj) && HasRNGSeed(ii) && HasRNGSeed(jj)
            sameOrder(ii,jj)    = isequal(seedSeq{ii},   seedSeq{jj});
            sameMultiset(ii,jj) = isequal(seedCount{ii}, seedCount{jj});
        end
    end
end

% Compare vs the first file that has RNG seeds (if any)
sameOrderAsFirst     = false(n,1);
sameMultisetAsFirst  = false(n,1);
missingFromFirst     = cell(n,1);
extraComparedToFirst = cell(n,1);

validIdx = find(ReadOK & HasRNGSeed);
if ~isempty(validIdx)
    ref        = validIdx(1);
    refCounts  = seedCount{ref};
    refSeq     = seedSeq{ref};
    for i = 1:n
        if ReadOK(i) && HasRNGSeed(i)
            sameOrderAsFirst(i)    = isequal(seedSeq{i},   refSeq);
            sameMultisetAsFirst(i) = isequal(seedCount{i}, refCounts);
            if ~sameMultisetAsFirst(i)
                [missingFromFirst{i}, extraComparedToFirst{i}] = diffMultiset(refCounts, seedCount{i});
            else
                missingFromFirst{i}     = {};
                extraComparedToFirst{i} = {};
            end
            if ~sameOrderAsFirst(i)
                [IssueBits(i), IssueList(i)] = addIssue(IssueBits(i), IssueList(i), ISS.BadAgainstFirst_Order, 'Seed order differs from first');
            end
            if ~sameMultisetAsFirst(i)
                [IssueBits(i), IssueList(i)] = addIssue(IssueBits(i), IssueList(i), ISS.BadAgainstFirst_Multi, 'Seed multiset differs from first');
            end
        else
            sameOrderAsFirst(i)    = false;
            sameMultisetAsFirst(i) = false;
            missingFromFirst{i}     = {};
            extraComparedToFirst{i} = {};
        end
    end
end

% ----------------------------- Assemble outputs ------------------------------ %
fileStats = table(files, fullpaths, ReadOK, TotalRows, FeasibilityChecked, InfeasibleRows, ValidRows, ...
                  ExpectedRowsCol, ExpectedRowsOK, HasRNGSeed, ConsideredRows, MissingSeedCount, ...
                  UniqueSeedCount, HasDuplicates, DistinctOK, ...
    'VariableNames', {'File','FullPath','ReadOK','TotalRows','FeasibilityChecked','InfeasibleRows','ValidRows', ...
                      'ExpectedRows','ExpectedRowsOK','HasRNGSeed','ConsideredRows','MissingSeedCount', ...
                      'UniqueSeedCount','HasDuplicates','DistinctOK'});

rngSummary = table(files, sameOrderAsFirst, sameMultisetAsFirst, missingFromFirst, extraComparedToFirst, ...
    'VariableNames', {'File','SameOrderAsFirst','SameMultisetAsFirst','MissingFromFirst','ExtraComparedToFirst'});

[IssuesCount, IssuesList, Bits] = finalizeIssues(IssueBits, IssueList);
problems = table(files, IssuesCount, IssuesList, Bits, ...
    'VariableNames', {'File','IssuesCount','Issues','IssueBits'});

% ----------------------------- Overall OK roll-up ---------------------------- %
% NOTE: MATLAB's ALL does not support 'omitnan'. To ignore NaNs, use logical guards.
maskRNG = fileStats.ReadOK & fileStats.HasRNGSeed;   % only files where RNG checks make sense

ok = all(fileStats.ReadOK) ...
     && all( (fileStats.TotalRows > 0) | isnan(fileStats.TotalRows) ) ...
     && (isempty(opt.expectedRows) || all(fileStats.ExpectedRowsOK)) ...
     && all(fileStats.HasRNGSeed) ...
     && all(fileStats.DistinctOK) ...
     && (~opt.requireNoInfeasible || all(fileStats.InfeasibleRows == 0)) ...
     && (~opt.requireSameMultiset || ~any(maskRNG) || all(rngSummary.SameMultisetAsFirst(maskRNG))) ...
     && (~opt.requireSameOrder    || ~any(maskRNG) || all(rngSummary.SameOrderAsFirst(maskRNG)));

% Package
audit = struct();
audit.files     = files;
audit.fullpaths = fullpaths;
audit.fileStats = fileStats;
audit.rngSummary= rngSummary;
audit.pairwise  = struct('sameOrder', sameOrder, 'sameMultiset', sameMultiset, 'labels', files);
audit.problems  = problems;
audit.ok        = ok;

% ------------------------------- Verbose print -------------------------------- %
if opt.verbose
    fprintf('audit_csvs: matched %d file(s) via "%s"\n', n, pattern);
    fprintf('  ReadOK: %d/%d   HasRNGSeed: %d/%d   DistinctOK: %d/%d\n', ...
        nnz(fileStats.ReadOK), n, nnz(fileStats.HasRNGSeed), n, nnz(fileStats.DistinctOK), n);
    if ~isempty(opt.expectedRows)
        fprintf('  ExpectedRows >= %d: %d/%d\n', opt.expectedRows, nnz(fileStats.ExpectedRowsOK), n);
    end
    disp('==== File Stats ====');
    disp(fileStats);
    disp('==== RNG vs First ====');
    disp(rngSummary);
    bad = problems.IssuesCount > 0;
    if any(bad)
        disp('==== Problems Detected ====');
        disp(problems(bad,:));
    else
        disp('==== No problems detected ====');
    end
    fprintf('Overall OK: %s\n', string(ok));
end
end

% ================================ Helpers ===================================== %

function x = maybe2double(x)
    if isempty(x), x = NaN; end
end

function [bitsOut, listOut] = addIssue(bitsIn, listIn, bitVal, msg)
% Set a bit and append a message (dedupe-friendly).
    bitsOut = bitor(bitsIn, uint32(bitVal));
    if strlength(listIn) == 0
        listOut = string(msg);
    else
        parts = split(listIn, '; ');
        if ~any(parts == string(msg))
            listOut = listIn + "; " + string(msg);
        else
            listOut = listIn;
        end
    end
end

function [cnt, list, bits] = finalizeIssues(bits, list)
% Return counts and ensure empty messages are explicit.
    cnt  = zeros(numel(bits),1);
    out  = strings(numel(bits),1);
    for i = 1:numel(bits)
        if strlength(list(i)) == 0
            out(i) = "";
            cnt(i) = 0;
        else
            parts = split(list(i), '; ');
            cnt(i) = numel(parts);
            out(i) = list(i);
        end
    end
    list = out; bits = bits;
end

function cmap = multisetCount(vec)
% Count occurrences of each unique element (as string) in vec.
% Excludes missing strings ("" or <missing>).
    vec = string(vec(:));
    vec = vec(~ismissing(vec) & strlength(vec) > 0);
    [u, ~, ic] = unique(vec);
    cnt = accumarray(ic, 1);
    cmap = containers.Map(cellstr(u), num2cell(cnt));
end

function [missing, extra] = diffMultiset(refMap, curMap)
% Differences between two containers.Map<string,double> counts.
    rk = refMap.keys; ck = curMap.keys;
    allKeys = union(rk, ck);
    missing = {};
    extra   = {};
    for i = 1:numel(allKeys)
        key = allKeys{i};
        r = 0; if isKey(refMap, key), r = refMap(key); end
        c = 0; if isKey(curMap, key), c = curMap(key); end
        if r > c
            missing{end+1,1} = sprintf('%s: %d missing', key, r - c); %#ok<AGROW>
        elseif c > r
            extra{end+1,1}   = sprintf('%s: %d extra',   key, c - r); %#ok<AGROW>
        end
    end
end

function mustBeTextScalar(x)
    if ~(ischar(x) || (isstring(x) && isscalar(x)))
        error('Value must be a text scalar (char or 1x1 string).');
    end
end

function tf = isTextScalar(x)
    tf = ischar(x) || (isstring(x) && isscalar(x));
end
