function call_multimodel(task_idx, opts)
% CALL_MULTIMODEL
% ------------------------------------------------------------------------------
% Changelog
%   2026-10-24: Created, forked from call_rand_topo_w_dist.m (same grid build,
%               option, seed and error-log handling). The task index selects
%               one (Q, weight point) combination; all nodes are AD-active.
% ------------------------------------------------------------------------------
% Purpose
%   Run the placement problem with a per-node model cap Q at one point of the
%   weight-sweep grid, over a reproducible list of RNG seeds. The grid and its
%   order are those of call_rand_topo_w_dist.m, so grid point k here is the
%   weight-sweep task k, and the runs pair with the weight sweep by seed.
%
% Task table (task = (q - 1) * nPairs + k)
%   Ordered by Q (opts.QValues), then grid point k (descending perf, ascending
%   cpu). With the defaults: 2 x 66 = 132 tasks; tasks 1-66 are Q = 2 and
%   67-132 are Q = 8 (the number of models, i.e. no cap).
%   call_multimodel("list") prints the table and runs nothing.
%
% For each seed, calls
%   algo_additional_formulation_parts(rngSeed, perf, cpu, BaseWeightBudget, ...
%       DuKpiAtCu, Q, KpiConfigPolicy, DetectConfigPolicy, AdScenario, ...
%       ScopeLabel, ScopeOverrides, "multimodel", 0)
%
% Inputs
%   task_idx  1-based integer index into the task table, or "list"
%   opts      struct (optional; lower_snake aliases accepted):
%     QValues            positive integers      (default [2 8])
%     FracStep           double > 0             (default 0.1; snapped to 1/K)
%     NumRuns            positive integer       (default 250)
%     SeedFile           string/char            (default "seeds_2025_09_22.mat")
%     BaseWeightBudget   double > 0             (default 10)
%     DuKpiAtCu          logical                (default true)
%     KpiConfigPolicy    "per_model"|"tier_uniform"   (default "per_model")
%     DetectConfigPolicy "edge_tight"|"nrt_band"|"nonrt_band" (default "edge_tight")
%     AdScenario         "broad"|"ue_attack"    (default "broad")
%     ScopeLabel         string/char            (default "balanced")
%     ScopeOverrides     struct                 (default struct())
%     ErrorLog           string/char            (default "error_multimodel.log")
%
% Files produced
%   - result_multimodel_q_<Q>_perf_<..>_cpu_<..>_req_<..>.csv (one row per run,
%     appended by the algo); ..._infeasible.csv for runs without a feasible point.
%   - Short rolling error log: opts.ErrorLog (append-only).
% ------------------------------------------------------------------------------

    if nargin < 1
        error('task_idx must be a positive integer scalar (1-based index) or "list".');
    end
    list_only = (ischar(task_idx) || isstring(task_idx)) && strcmpi(string(task_idx), "list");
    if ~list_only && (~isnumeric(task_idx) || ~isscalar(task_idx) ...
            || task_idx < 1 || task_idx ~= floor(task_idx))
        error('task_idx must be a positive integer scalar (1-based index) or "list".');
    end
    if nargin < 2 || isempty(opts)
        opts = struct();
    elseif ~isstruct(opts)
        error('opts must be a struct (or omitted).');
    end

    % ---------- defaults ----------
    DEF = struct( ...
        'QValues',            [2 8], ...
        'FracStep',           0.1, ...
        'NumRuns',            250, ...
        'SeedFile',           "seeds_2025_09_22.mat", ...
        'BaseWeightBudget',   10, ...
        'DuKpiAtCu',          true, ...
        'KpiConfigPolicy',    "per_model", ...
        'DetectConfigPolicy', "edge_tight", ...
        'AdScenario',         "broad", ...
        'ScopeLabel',         "balanced", ...
        'ScopeOverrides',     struct(), ...
        'ErrorLog',           "error_multimodel.log" );

    % ---------- accept runner aliases (lower_snake → canonical) ----------
    alias = {
        'q_values','QValues'
        'frac_step','FracStep'
        'num_runs','NumRuns'
        'seed_file','SeedFile'
        'base_weight_budget','BaseWeightBudget'
        'du_kpi_at_cu','DuKpiAtCu'
        'kpi_config_policy','KpiConfigPolicy'
        'detect_config_policy','DetectConfigPolicy'
        'ad_scenario','AdScenario'
        'scope_label','ScopeLabel'
        'scope_overrides','ScopeOverrides'
        'error_log','ErrorLog'
    };
    for i = 1:size(alias,1)
        src = alias{i,1};
        dst = alias{i,2};
        if isfield(opts, src) && ~isfield(opts, dst)
            opts.(dst) = opts.(src);
        end
    end

    % ---------- merge defaults ----------
    F = fieldnames(DEF);
    for i = 1:numel(F)
        f = F{i};
        if ~isfield(opts, f) || isempty(opts.(f))
            opts.(f) = DEF.(f);
        end
    end

    % ---------- normalize types (string/char/logical) ----------
    toStr = @(x) string(x);
    opts.SeedFile           = toStr(opts.SeedFile);
    opts.KpiConfigPolicy    = toStr(opts.KpiConfigPolicy);
    opts.DetectConfigPolicy = toStr(opts.DetectConfigPolicy);
    opts.AdScenario         = toStr(opts.AdScenario);
    opts.ScopeLabel         = toStr(opts.ScopeLabel);
    if ~islogical(opts.DuKpiAtCu), opts.DuKpiAtCu = logical(opts.DuKpiAtCu); end

    % ---------- validate values ----------
    q = opts.QValues(:).';
    if ~(isnumeric(q) && ~isempty(q) && all(isfinite(q)) && all(q >= 1) && all(q == floor(q)) ...
            && numel(unique(q)) == numel(q))
        error('opts.QValues must be distinct positive integers.');
    end
    if ~(isscalar(opts.FracStep) && isfinite(opts.FracStep) && opts.FracStep > 0)
        error('opts.FracStep must be a positive scalar.');
    end
    if ~(isscalar(opts.NumRuns) && isfinite(opts.NumRuns) && opts.NumRuns > 0 && floor(opts.NumRuns)==opts.NumRuns)
        error('opts.NumRuns must be a positive integer.');
    end
    if ~(isscalar(opts.BaseWeightBudget) && isfinite(opts.BaseWeightBudget) && opts.BaseWeightBudget > 0)
        error('opts.BaseWeightBudget must be a positive scalar.');
    end
    if ~isstruct(opts.ScopeOverrides)
        error('opts.ScopeOverrides must be a struct.');
    end
    mustBeMember_str(opts.KpiConfigPolicy,    ["per_model","tier_uniform"], 'KpiConfigPolicy');
    mustBeMember_str(opts.DetectConfigPolicy, ["edge_tight","nrt_band","nonrt_band"], 'DetectConfigPolicy');
    mustBeMember_str(opts.AdScenario,         ["broad","ue_attack"], 'AdScenario');

    % =========================== Grid build ==================================
    % Same lattice and order as call_rand_topo_w_dist.m.
    K = max(1, round(1/opts.FracStep));   % snap to rational grid
    frac_step = 1 / K;

    [iPerf, iCPU] = ndgrid(0:K, 0:K);
    mask  = (iPerf + iCPU) <= K;
    pairs = [iPerf(mask), iCPU(mask)] / K;      % [perf, cpu]
    pairs = sortrows(pairs, [-1, +2]);
    nPairs = size(pairs,1);

    % =========================== Task table ==================================
    nQ = numel(q);
    nTasks = nQ * nPairs;

    if list_only
        fprintf('call_multimodel task table (%d tasks, step=%.4g):\n', nTasks, frac_step);
        fprintf('  task    Q   point    perf   cpu    req\n');
        for t = 1:nTasks
            [qq, kk] = task_values(t);
            fprintf('  %4d  %3d   %4d   %.3f  %.3f  %.3f\n', t, qq, kk, pairs(kk,1), pairs(kk,2), ...
                    1 - pairs(kk,1) - pairs(kk,2));
        end
        return
    end

    if task_idx > nTasks
        error('task_idx must be in [1, %d].', nTasks);
    end
    [Q, frac_pair_idx] = task_values(task_idx);

    perf_frac = pairs(frac_pair_idx, 1);
    cpu_frac  = pairs(frac_pair_idx, 2);
    req_frac  = 1 - perf_frac - cpu_frac;

    fprintf('=== Task %d/%d: Q=%d | grid point %d/%d: perf=%.2f, cpu=%.2f, req=%.2f (step=%.4g) ===\n', ...
            task_idx, nTasks, Q, frac_pair_idx, nPairs, perf_frac, cpu_frac, req_frac, frac_step);

    % =========================== Seeds =======================================
    S = load(opts.SeedFile);
    if ~isfield(S, 'seeds')
        error('Seed file "%s" must contain a variable named "seeds".', opts.SeedFile);
    end
    seeds = S.seeds(:);
    if numel(seeds) < opts.NumRuns
        error('Seed file "%s" has only %d seed(s), need at least %d.', ...
              opts.SeedFile, numel(seeds), opts.NumRuns);
    end
    seeds_used = seeds(1:opts.NumRuns);
    u = numel(unique(seeds_used));
    if u < opts.NumRuns
        error('The first %d seed(s) in "%s" are not all unique (found %d distinct) -- runs would share an RNG seed.', ...
              opts.NumRuns, opts.SeedFile, u);
    end

    % Echo configuration for traceability
    try ov_str = jsonencode(opts.ScopeOverrides); catch, ov_str = '<struct>'; end
    fprintf(['Config | runs=%d | budget=%.3g | du_kpi_at_cu=%d | Q=%d | ', ...
             'kpi=%s | detect=%s | ad=%s | scope=%s | seedFile=%s\n'], ...
            opts.NumRuns, opts.BaseWeightBudget, opts.DuKpiAtCu, Q, ...
            opts.KpiConfigPolicy, opts.DetectConfigPolicy, opts.AdScenario, ...
            opts.ScopeLabel, opts.SeedFile);
    fprintf('Scope overrides: %s\n', ov_str);

    % =========================== Loop runs ===================================
    errLog = char(opts.ErrorLog);   % fopen accepts char & string; char is safest

    for runIdx = 1:opts.NumRuns
        rngSeed = seeds(runIdx);

        fprintf('  Run %2d/%2d | seed=%8d | Q=%d perf=%.2f cpu=%.2f -> ', ...
                runIdx, opts.NumRuns, rngSeed, Q, perf_frac, cpu_frac);

        try
            % One simulation → algo writes/appends its CSV result row
            algo_additional_formulation_parts( ...
                rngSeed, ...
                perf_frac, cpu_frac, opts.BaseWeightBudget, ...
                opts.DuKpiAtCu, Q, opts.KpiConfigPolicy, opts.DetectConfigPolicy, opts.AdScenario, ...
                opts.ScopeLabel, opts.ScopeOverrides, "multimodel", 0);

            fprintf("done.\n");

        catch ME
            fprintf("FAILED!\n");

            % UTC timestamp w/ millis
            ts = datetime('now','TimeZone','UTC','Format','yyyy-MM-dd HH:mm:ss.SSS');
            line = sprintf('%sZ | task=%d/%d Q=%d pair=%d/%d perf=%.2f cpu=%.2f seed=%d | scope=%s | error=%s\n', ...
                           char(ts), task_idx, nTasks, Q, frac_pair_idx, nPairs, perf_frac, cpu_frac, rngSeed, ...
                           string(opts.ScopeLabel), ME.message);

            append_line(errLog, line);
        end
    end

    fprintf('=== Completed: task %d/%d (Q=%d, perf=%.2f, cpu=%.2f, req=%.2f) ===\n', ...
            task_idx, nTasks, Q, perf_frac, cpu_frac, req_frac);

    % --------------------------- local helpers ------------------------------
    function [qq, kk] = task_values(t)
        qq = q(floor((t - 1) / nPairs) + 1);
        kk = mod(t - 1, nPairs) + 1;
    end

    function append_line(filename, text)
        fid = fopen(filename, 'a');
        if fid < 0
            warning('Could not open %s for appending.', filename);
            return;
        end
        cleaner = onCleanup(@() fclose(fid));
        fprintf(fid, '%s', text);
    end

    function mustBeMember_str(val, allowed, name)
        if ~any(val == allowed)
            error('opts.%s must be one of: %s (got "%s").', ...
                  name, strjoin(allowed, ', '), val);
        end
    end
end
