function call_baseline_comparison(method_idx, opts)
% CALL_BASELINE_COMPARISON
% ------------------------------------------------------------------------------
% Changelog
%   2026-10-12:
%     - Forked from call_profile_mix_grid.m. Same run-loop/seed/error-log
%       machinery. The swept axis is the baseline method (method_idx picks one
%       entry of opts.Methods) at one fixed point on the weight simplex
%       (PerfFrac, CpuFrac, default exact thirds) and at the single request
%       mix and topology that algo_baseline_comparison.m uses (the
%       weight-sweep configuration: 1/4/10/30 nodes, 30 requests, 10 per
%       profile).
%   2026-10-12 (2):
%     - The method list now includes the solver-free greedy, greedy_priority and
%       random (baseline_heuristic.m) and the test-only rule_light and rule_heavy.
%   2026-10-13:
%     - The method list also includes greedy_priority_exchange, the ninth
%       default method (the test-only rule_light and rule_heavy follow it).
% ------------------------------------------------------------------------------
% Purpose
%   Run the placement problem under ONE baseline method (or SSOrch itself,
%   method "ssorch") at a fixed (PerfFrac, CpuFrac) point, over a
%   reproducible list of RNG seeds. Running every method over the same seeds
%   gives instance-for-instance (paired) comparisons.
%
% What this does
%   1) Selects ONE method by index (method_idx) from opts.Methods.
%   2) Loads a reproducible seed list from disk and loops over seeds.
%   3) For each seed, calls:
%        algo_baseline_comparison(rngSeed, PerfFrac, CpuFrac, BaseWeightBudget, ...
%                                 DuKpiAtCu, MaxModelsPerNode, KpiConfigPolicy, ...
%                                 DetectConfigPolicy, AdScenario, ScopeLabel, ...
%                                 ScopeOverrides, method)
%   4) Logs successes/failures to a rolling .log file.
%
% Inputs (explicit; no environment-variable fallbacks)
%   method_idx  (required, 1-based integer)
%     Index into opts.Methods.
%
%   opts (positional struct; all explicit with sensible defaults)
%     Required? No. If omitted or empty, defaults are used.
%     Fields (case-insensitive; lower_snake aliases accepted, see below):
%       Methods            string array           (default ["ssorch","edge_only",
%                                                   "centralized_only","self_light",
%                                                   "self_heavy","greedy",
%                                                   "greedy_priority","random",
%                                                   "greedy_priority_exchange"]; the
%                                                   test-only "rule_light" and
%                                                   "rule_heavy" are also accepted;
%                                                   see baseline_mask.m and
%                                                   baseline_heuristic.m)
%       PerfFrac           0 <= double <= 1       (default 1/3)
%       CpuFrac            0 <= double <= 1       (default 1/3)
%       NumRuns            positive integer       (default 250)
%       SeedFile           string/char            (default "seeds_2025_09_22.mat")
%       BaseWeightBudget   double > 0             (default 10)
%       DuKpiAtCu          logical                (default true)
%       MaxModelsPerNode   positive integer       (default 1; Q_n, Eq.(4)'s
%                                                   per-node model cap)
%       KpiConfigPolicy    "per_model"|"tier_uniform"   (default "per_model")
%       DetectConfigPolicy "edge_tight"|"nrt_band"|"nonrt_band" (default "edge_tight")
%       AdScenario         "broad"|"ue_attack"    (default "broad")
%       ScopeLabel         string/char            (default "balanced")
%       ScopeOverrides     struct                 (default struct())
%       ErrorLog           string/char            (default "error_baseline_comparison.log")
%
%   Aliases (accepted field names from runner scripts):
%     methods→Methods, perf_frac→PerfFrac, cpu_frac→CpuFrac,
%     num_runs→NumRuns, seed_file→SeedFile,
%     base_weight_budget→BaseWeightBudget, du_kpi_at_cu→DuKpiAtCu,
%     max_models_per_node→MaxModelsPerNode,
%     kpi_config_policy→KpiConfigPolicy, detect_config_policy→DetectConfigPolicy,
%     ad_scenario→AdScenario, scope_label→ScopeLabel, scope_overrides→ScopeOverrides,
%     error_log→ErrorLog
%
% Files expected
%   - opts.SeedFile must contain a vector variable named 'seeds'.
%
% Files produced
%   - result_baseline_comparison_<method>_perf_<..>_cpu_<..>_req_<..>.csv:
%     one row per feasible run, appended by the algo.
%   - ..._infeasible.csv with the same stem: one row per run whose restricted
%     problem has no feasible point (identifier and solver-status columns only).
%   - Short rolling error log: opts.ErrorLog (append-only).
%
% Examples
%   % All defaults (exact thirds, 250 seeds), the 2nd method (edge_only):
%   call_baseline_comparison(2);
%
%   % With a struct (recommended for batch runners):
%   opts = struct('PerfFrac',1/3, 'CpuFrac',1/3, 'NumRuns',250, ...
%                 'SeedFile',"seeds_2025_09_22.mat", 'BaseWeightBudget',10, ...
%                 'DuKpiAtCu',true, 'MaxModelsPerNode',1, ...
%                 'KpiConfigPolicy',"per_model", 'DetectConfigPolicy',"edge_tight", ...
%                 'AdScenario',"broad", 'ScopeLabel',"balanced", ...
%                 'ScopeOverrides',struct(), 'ErrorLog',"error_baseline_comparison.log");
%   call_baseline_comparison(2, opts);
% ------------------------------------------------------------------------------

    % ---------- basic input checks (positional only) ----------
    if nargin < 1 || ~isscalar(method_idx) || method_idx < 1 || method_idx ~= floor(method_idx)
        error('method_idx must be a positive integer scalar (1-based index).');
    end
    if nargin < 2 || isempty(opts)
        opts = struct();
    elseif ~isstruct(opts)
        error('opts must be a struct (or omitted).');
    end

    % Must list exactly the methods that algo_baseline_comparison.m / baseline_mask.m / baseline_heuristic.m implement.
    known_methods = ["ssorch","edge_only","centralized_only","self_light","self_heavy", ...
                     "greedy","greedy_priority","random","greedy_priority_exchange", ...
                     "rule_light","rule_heavy"];
    % Default list: the methods of the baseline tables (rule_light/rule_heavy are test-only).
    production_methods = known_methods(1:9);

    % ---------- defaults ----------
    DEF = struct( ...
        'Methods',            production_methods, ...
        'PerfFrac',           1/3, ...
        'CpuFrac',            1/3, ...
        'NumRuns',            250, ...
        'SeedFile',           "seeds_2025_09_22.mat", ...
        'BaseWeightBudget',   10, ...
        'DuKpiAtCu',          true, ...
        'MaxModelsPerNode',   1, ...
        'KpiConfigPolicy',    "per_model", ...
        'DetectConfigPolicy', "edge_tight", ...
        'AdScenario',         "broad", ...
        'ScopeLabel',         "balanced", ...
        'ScopeOverrides',     struct(), ...
        'ErrorLog',           "error_baseline_comparison.log" );

    % ---------- accept runner aliases (lower_snake → canonical) ----------
    alias = {
        'methods','Methods'
        'perf_frac','PerfFrac'
        'cpu_frac','CpuFrac'
        'num_runs','NumRuns'
        'seed_file','SeedFile'
        'base_weight_budget','BaseWeightBudget'
        'du_kpi_at_cu','DuKpiAtCu'
        'max_models_per_node','MaxModelsPerNode'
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
    opts.Methods            = toStr(opts.Methods);
    opts.SeedFile           = toStr(opts.SeedFile);
    opts.KpiConfigPolicy    = toStr(opts.KpiConfigPolicy);
    opts.DetectConfigPolicy = toStr(opts.DetectConfigPolicy);
    opts.AdScenario         = toStr(opts.AdScenario);
    opts.ScopeLabel         = toStr(opts.ScopeLabel);
    if ~islogical(opts.DuKpiAtCu), opts.DuKpiAtCu = logical(opts.DuKpiAtCu); end

    % ---------- validate values ----------
    if ~all(ismember(opts.Methods, known_methods))
        error('opts.Methods has unknown entries (%s). Known methods: %s.', ...
              strjoin(opts.Methods(~ismember(opts.Methods, known_methods)), ', '), strjoin(known_methods, ', '));
    end
    if ~(isscalar(opts.PerfFrac) && isfinite(opts.PerfFrac) && opts.PerfFrac >= 0 && opts.PerfFrac <= 1)
        error('opts.PerfFrac must be a scalar in [0,1].');
    end
    if ~(isscalar(opts.CpuFrac) && isfinite(opts.CpuFrac) && opts.CpuFrac >= 0 && opts.CpuFrac <= 1)
        error('opts.CpuFrac must be a scalar in [0,1].');
    end
    if ~(isscalar(opts.NumRuns) && isfinite(opts.NumRuns) && opts.NumRuns > 0 && floor(opts.NumRuns)==opts.NumRuns)
        error('opts.NumRuns must be a positive integer.');
    end
    if ~(isscalar(opts.BaseWeightBudget) && isfinite(opts.BaseWeightBudget) && opts.BaseWeightBudget > 0)
        error('opts.BaseWeightBudget must be a positive scalar.');
    end
    if ~(isscalar(opts.MaxModelsPerNode) && isfinite(opts.MaxModelsPerNode) ...
            && opts.MaxModelsPerNode >= 1 && floor(opts.MaxModelsPerNode) == opts.MaxModelsPerNode)
        error('opts.MaxModelsPerNode must be a positive integer.');
    end
    if ~isstruct(opts.ScopeOverrides)
        error('opts.ScopeOverrides must be a struct.');
    end
    mustBeMember_str(opts.KpiConfigPolicy,    ["per_model","tier_uniform"], 'KpiConfigPolicy');
    mustBeMember_str(opts.DetectConfigPolicy, ["edge_tight","nrt_band","nonrt_band"], 'DetectConfigPolicy');
    mustBeMember_str(opts.AdScenario,         ["broad","ue_attack"], 'AdScenario');

    % ---------- validate weight simplex (fixed Perf/Cpu) ----------
    wsum = opts.PerfFrac + opts.CpuFrac;
    if wsum > 1 + 1e-12
        error('PerfFrac + CpuFrac must be ≤ 1. Got %.6f.', wsum);
    elseif wsum > 1
        % tiny FP guard: snap within tolerance
        opts.CpuFrac = min(opts.CpuFrac, 1 - opts.PerfFrac);
    end
    req_frac = 1 - opts.PerfFrac - opts.CpuFrac;

    % =========================== Select method ===============================
    nMethods = numel(opts.Methods);
    if method_idx < 1 || method_idx > nMethods
        error('method_idx must be in [1, %d].', nMethods);
    end
    method = char(opts.Methods(method_idx));

    fprintf('=== Method %d/%d: %s ===\n', method_idx, nMethods, method);
    fprintf('Fixed weights | perf=%.2f, cpu=%.2f, req=%.2f | budget=%.3g\n', ...
            opts.PerfFrac, opts.CpuFrac, req_frac, opts.BaseWeightBudget);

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
    fprintf(['Config | runs=%d | du_kpi_at_cu=%d | max_models_per_node=%d | kpi=%s | detect=%s | ad=%s | ', ...
             'scope=%s | seedFile=%s\n'], ...
            opts.NumRuns, opts.DuKpiAtCu, opts.MaxModelsPerNode, opts.KpiConfigPolicy, opts.DetectConfigPolicy, ...
            opts.AdScenario, opts.ScopeLabel, opts.SeedFile);
    fprintf('Scope overrides: %s\n', ov_str);

    % =========================== Loop runs ==================================
    errLog = char(opts.ErrorLog);   % fopen accepts char & string; char is safest

    for runIdx = 1:opts.NumRuns
        rngSeed = seeds(runIdx);

        fprintf('  Run %2d/%2d | seed=%8d | method=%s -> ', runIdx, opts.NumRuns, rngSeed, method);

        try
            % One simulation → algo writes/appends its CSV result row
            algo_baseline_comparison( ...
                rngSeed, ...
                opts.PerfFrac, opts.CpuFrac, opts.BaseWeightBudget, ...
                opts.DuKpiAtCu, opts.MaxModelsPerNode, opts.KpiConfigPolicy, opts.DetectConfigPolicy, opts.AdScenario, ...
                opts.ScopeLabel, opts.ScopeOverrides, method);

            fprintf("done.\n");

        catch ME
            fprintf("FAILED!\n");

            % UTC timestamp w/ millis
            ts = datetime('now','TimeZone','UTC','Format','yyyy-MM-dd HH:mm:ss.SSS');
            line = sprintf('%sZ | method=%s seed=%d | scope=%s | error=%s\n', ...
                           char(ts), method, rngSeed, string(opts.ScopeLabel), ME.message);

            append_line(errLog, line);
        end
    end

    fprintf('=== Completed: method %d/%d (%s) | perf=%.2f, cpu=%.2f, req=%.2f ===\n', ...
            method_idx, nMethods, method, opts.PerfFrac, opts.CpuFrac, req_frac);

    % --------------------------- local helpers ------------------------------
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
