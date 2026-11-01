function call_activation(task_idx, opts)
% CALL_ACTIVATION
% ------------------------------------------------------------------------------
% Changelog
%   2026-10-24: Created, forked from call_baseline_comparison.m (same option,
%               seed and error-log handling). The task index selects one
%               (Q, weight point, AD-inactive fraction) combination.
% ------------------------------------------------------------------------------
% Purpose
%   Run the placement problem with a share of the CUs and DUs AD-inactive, at
%   one (Q, weight point, fraction) combination, over a reproducible list of
%   RNG seeds. Every combination uses the same seeds, so the comparisons
%   across fractions and Q are paired.
%
% Task table (task = ((q - 1) * nW + w - 1) * nF + f)
%   Ordered by Q (opts.QValues), then weight point (rows of
%   opts.WeightPoints), then fraction (opts.Fractions). With the defaults:
%   4 x 4 x 11 = 176 tasks; tasks 1-44 are Q = 1.
%   call_activation("list") prints the table and runs nothing.
%
% For each seed, calls
%   algo_additional_formulation_parts(rngSeed, perf, cpu, BaseWeightBudget, ...
%       DuKpiAtCu, Q, KpiConfigPolicy, DetectConfigPolicy, AdScenario, ...
%       ScopeLabel, ScopeOverrides, "activation", fraction)
%
% Inputs
%   task_idx  1-based integer index into the task table, or "list"
%   opts      struct (optional; lower_snake aliases accepted):
%     QValues            positive integers      (default [1 2 3 8]; 8 = number of
%                                                  models, i.e. no cap)
%     WeightPoints       W x 2 [PerfFrac CpuFrac] (default thirds, [0.8 0.1],
%                                                  [0.1 0.1], [0.1 0.8]; ReqFrac is
%                                                  1 - PerfFrac - CpuFrac)
%     Fractions          values in [0,1]        (default (0:10)/10)
%     NumRuns            positive integer       (default 250)
%     SeedFile           string/char            (default "seeds_2025_09_22.mat")
%     BaseWeightBudget   double > 0             (default 10)
%     DuKpiAtCu          logical                (default true)
%     KpiConfigPolicy    "per_model"|"tier_uniform"   (default "per_model")
%     DetectConfigPolicy "edge_tight"|"nrt_band"|"nonrt_band" (default "edge_tight")
%     AdScenario         "broad"|"ue_attack"    (default "broad")
%     ScopeLabel         string/char            (default "balanced")
%     ScopeOverrides     struct                 (default struct())
%     ErrorLog           string/char            (default "error_activation.log")
%
% Files produced
%   - result_activation_q_<Q>_frac_<f>_perf_<..>_cpu_<..>_req_<..>.csv (one row
%     per run, appended by the algo); ..._infeasible.csv for runs without a
%     feasible point.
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
    % Weight points as exact expressions: k/10 gives the same doubles as the
    % weight-sweep grid of call_rand_topo_w_dist.m.
    DEF = struct( ...
        'QValues',            [1 2 3 8], ...
        'WeightPoints',       [1/3 1/3; 8/10 1/10; 1/10 1/10; 1/10 8/10], ...
        'Fractions',          (0:10)/10, ...
        'NumRuns',            250, ...
        'SeedFile',           "seeds_2025_09_22.mat", ...
        'BaseWeightBudget',   10, ...
        'DuKpiAtCu',          true, ...
        'KpiConfigPolicy',    "per_model", ...
        'DetectConfigPolicy', "edge_tight", ...
        'AdScenario',         "broad", ...
        'ScopeLabel',         "balanced", ...
        'ScopeOverrides',     struct(), ...
        'ErrorLog',           "error_activation.log" );

    % ---------- accept runner aliases (lower_snake → canonical) ----------
    alias = {
        'q_values','QValues'
        'weight_points','WeightPoints'
        'fractions','Fractions'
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
    W = opts.WeightPoints;
    if ~(isnumeric(W) && size(W,2) == 2 && size(W,1) >= 1 && all(isfinite(W(:))) && all(W(:) >= 0) ...
            && all(sum(W,2) <= 1 + 1e-12))
        error('opts.WeightPoints must be a W x 2 matrix [PerfFrac CpuFrac] with PerfFrac + CpuFrac <= 1.');
    end
    fr = opts.Fractions(:).';
    if ~(isnumeric(fr) && ~isempty(fr) && all(isfinite(fr)) && all(fr >= 0) && all(fr <= 1) ...
            && numel(unique(fr)) == numel(fr))
        error('opts.Fractions must be distinct values in [0,1].');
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

    % =========================== Task table ==================================
    nQ = numel(q);  nW = size(W,1);  nF = numel(fr);
    nTasks = nQ * nW * nF;

    if list_only
        fprintf('call_activation task table (%d tasks):\n', nTasks);
        fprintf('  task    Q    perf   cpu    req    frac\n');
        for t = 1:nTasks
            [qq, pp, cc, ff] = task_values(t);
            fprintf('  %4d  %3d   %.3f  %.3f  %.3f  %.2f\n', t, qq, pp, cc, 1 - pp - cc, ff);
        end
        return
    end

    if task_idx > nTasks
        error('task_idx must be in [1, %d].', nTasks);
    end
    [Q, perf_frac, cpu_frac, frac] = task_values(task_idx);
    req_frac = 1 - perf_frac - cpu_frac;

    fprintf('=== Task %d/%d: Q=%d | perf=%.2f, cpu=%.2f, req=%.2f | AD-inactive fraction=%.2f ===\n', ...
            task_idx, nTasks, Q, perf_frac, cpu_frac, req_frac, frac);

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
    fprintf(['Config | runs=%d | budget=%.3g | du_kpi_at_cu=%d | kpi=%s | detect=%s | ad=%s | ', ...
             'scope=%s | seedFile=%s\n'], ...
            opts.NumRuns, opts.BaseWeightBudget, opts.DuKpiAtCu, opts.KpiConfigPolicy, ...
            opts.DetectConfigPolicy, opts.AdScenario, opts.ScopeLabel, opts.SeedFile);
    fprintf('Scope overrides: %s\n', ov_str);

    % =========================== Loop runs ===================================
    errLog = char(opts.ErrorLog);   % fopen accepts char & string; char is safest

    for runIdx = 1:opts.NumRuns
        rngSeed = seeds(runIdx);

        fprintf('  Run %2d/%2d | seed=%8d | Q=%d frac=%.2f -> ', runIdx, opts.NumRuns, rngSeed, Q, frac);

        try
            % One simulation → algo writes/appends its CSV result row
            algo_additional_formulation_parts( ...
                rngSeed, ...
                perf_frac, cpu_frac, opts.BaseWeightBudget, ...
                opts.DuKpiAtCu, Q, opts.KpiConfigPolicy, opts.DetectConfigPolicy, opts.AdScenario, ...
                opts.ScopeLabel, opts.ScopeOverrides, "activation", frac);

            fprintf("done.\n");

        catch ME
            fprintf("FAILED!\n");

            % UTC timestamp w/ millis
            ts = datetime('now','TimeZone','UTC','Format','yyyy-MM-dd HH:mm:ss.SSS');
            line = sprintf('%sZ | task=%d/%d Q=%d perf=%.2f cpu=%.2f frac=%.2f seed=%d | scope=%s | error=%s\n', ...
                           char(ts), task_idx, nTasks, Q, perf_frac, cpu_frac, frac, rngSeed, ...
                           string(opts.ScopeLabel), ME.message);

            append_line(errLog, line);
        end
    end

    fprintf('=== Completed: task %d/%d (Q=%d, perf=%.2f, cpu=%.2f, req=%.2f, frac=%.2f) ===\n', ...
            task_idx, nTasks, Q, perf_frac, cpu_frac, req_frac, frac);

    % --------------------------- local helpers ------------------------------
    function [qq, pp, cc, ff] = task_values(t)
        iq = floor((t - 1) / (nW * nF)) + 1;
        r  = mod(t - 1, nW * nF);
        iw = floor(r / nF) + 1;
        jf = mod(r, nF) + 1;
        qq = q(iq);
        pp = W(iw, 1);
        cc = W(iw, 2);
        ff = fr(jf);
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
