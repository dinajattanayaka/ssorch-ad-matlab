function call_node_ratio_du_per_cu(du_idx, opts)
% CALL_NODE_RATIO_DU_PER_CU
% ------------------------------------------------------------------------------
% Changelog
%   2026-09-27:
%     - Forked from call_rand_topo_w_dist.m's current state, inheriting its
%       already-landed fixes rather than re-deriving them: the
%       seeds(1:opts.NumRuns)-scoped uniqueness check (a whole-file check
%       can pass while the leading window the run loop actually consumes
%       still has a duplicate), the "seeds_2025_09_22.mat" SeedFile default
%       (the only seed file that actually exists in matlab/src/), and
%       opts.MaxModelsPerNode (default 1; Q_n, Eq.(4)'s per-node model
%       cap), threaded through to algo_node_ratio_du_per_cu.m's matching
%       input.
%     - New in this file: replaces the (perf_frac, cpu_frac) weight-simplex
%       lattice sweep with a du_idx sweep over opts.DuPerCUValues (default
%       1:12), holding PerfFrac/CpuFrac fixed per run and NumNearRT/CUPerNRT
%       fixed-by-default (overridable). DuPerCUValues accepts a numeric
%       vector or a parseable string expression (e.g. "1:12").
%     - Default opts.PerfFrac/CpuFrac changed 0.40/0.30 -> 1/3 each (so
%       PerfFrac=CpuFrac=ReqFrac=1/3 exactly), matching the fix already
%       applied to call_profile_mix_grid.m for the identical reason: the
%       old point gave one objective term a 10-percentage-point edge over
%       the other two with no stated reason for that specific asymmetry;
%       equal thirds need no justification beyond "equal weight to all
%       three objectives." This file and call_profile_mix_grid.m are the
%       same category of experiment (a fixed weight-point while sweeping a
%       different structural axis), so they should share the same
%       non-arbitrary default rather than diverge for no reason.
% ------------------------------------------------------------------------------
% Purpose
%   Sweep DU-per-CU degree while keeping numNearRT and CU-per-NearRT fixed,
%   and, for each RNG seed, call algo_node_ratio_du_per_cu which logs CSV rows.
%
% What this does
%   1) Picks a DU-per-CU value from a configured list (index = du_idx).
%   2) Loads a reproducible list of RNG seeds from disk.
%   3) For each seed, calls:
%        algo_node_ratio_du_per_cu(rngSeed, perf_frac, cpu_frac, base_weight_budget, ...
%                                  num_nearRT, cu_per_nearRT, du_per_cu, ...
%                                  du_kpi_at_cu, max_models_per_node, kpi_config_policy, ...
%                                  detect_config_policy, ad_scenario, scope_label, scope_overrides)
%   4) Logs successes/failures to a rolling .log file.
%
% Fixed-by-default (overridable in opts)
%   - num_nearRT    = 4
%   - cu_per_nearRT = 3
%
% Inputs
%   du_idx (required, 1-based integer)
%       Index into DU-per-CU candidate list.
%
%   opts (optional struct) -- all explicit with sensible defaults
%       % Topology ratio sweep
%       DuPerCUValues        numeric vector or string expr     (default 1:12)
%       NumNearRT            positive integer                  (default 4)
%       CUPerNRT             positive integer                  (default 3)
%
%       % Objective fractions (fixed per run here)
%       PerfFrac             double in [0,1]                   (default 1/3)
%       CpuFrac              double in [0,1]                   (default 1/3)
%
%       % Repetition controls
%       NumRuns              positive integer                  (default 50)
%       SeedFile             string/char                       (default "seeds_2025_09_22.mat")
%
%       % Algorithm knobs (forwarded)
%       BaseWeightBudget     double > 0                        (default 10)
%       DuKpiAtCu            logical                           (default true)
%       MaxModelsPerNode     positive integer                  (default 1; Q_n, Eq.(4)'s
%                                                                per-node model cap)
%       KpiConfigPolicy      "per_model"|"tier_uniform"        (default "per_model")
%       DetectConfigPolicy   "edge_tight"|"nrt_band"|"nonrt_band" (default "edge_tight")
%       AdScenario           "broad"|"ue_attack"               (default "broad")
%       ScopeLabel           string/char                       (default "balanced")
%       ScopeOverrides       struct                            (default struct())
%
%       % Logging
%       ErrorLog             string/char                       (default "error_node_ratio_du_per_cu.log")
%
% Aliases accepted (lower_snake → camel)
%   du_per_cu_values→DuPerCUValues, num_nearRT→NumNearRT, cu_per_nrt→CUPerNRT,
%   perf_frac→PerfFrac, cpu_frac→CpuFrac, num_runs→NumRuns, seed_file→SeedFile,
%   base_weight_budget→BaseWeightBudget, du_kpi_at_cu→DuKpiAtCu,
%   max_models_per_node→MaxModelsPerNode,
%   kpi_config_policy→KpiConfigPolicy, detect_config_policy→DetectConfigPolicy,
%   ad_scenario→AdScenario, scope_label→ScopeLabel, scope_overrides→ScopeOverrides,
%   error_log→ErrorLog
%
% Files expected
%   - opts.SeedFile must contain a vector variable named 'seeds'.
%
% Files produced
%   - CSV per run (written by algo_node_ratio_du_per_cu), with suffix:
%       nr_%d_cuNR_%d_duCU_%d
%   - Short rolling error log: opts.ErrorLog (append-only).
%
% Example
%   % Index 5 -> du_per_cu = 5 (with defaults)
%   call_node_ratio_du_per_cu(5);
%
%   % Custom DU list and policies
%   opts = struct('DuPerCUValues', [1 2 3 4 6 8 12], 'PerfFrac',0.5, 'CpuFrac',0.3, ...
%                 'NumRuns',20, 'SeedFile',"seeds_2025_09_22.mat", ...
%                 'DetectConfigPolicy',"nrt_band", 'ScopeLabel',"balanced");
%   call_node_ratio_du_per_cu(3, opts);  % selects du_per_cu = 3
% ------------------------------------------------------------------------------

    % ---------- basic input checks ----------
    if nargin < 1 || ~isscalar(du_idx) || du_idx < 1 || du_idx ~= floor(du_idx)
        error('du_idx must be a positive integer scalar.');
    end
    if nargin < 2 || isempty(opts)
        opts = struct();
    elseif ~isstruct(opts)
        error('opts must be a struct (or omitted).');
    end

    % ---------- defaults ----------
    DEF = struct( ...
        'DuPerCUValues',       1:12, ...
        'NumNearRT',           4, ...
        'CUPerNRT',            3, ...
        'PerfFrac',            1/3, ...
        'CpuFrac',             1/3, ...
        'NumRuns',             50, ...
        'SeedFile',            "seeds_2025_09_22.mat", ...
        'BaseWeightBudget',    10, ...
        'DuKpiAtCu',           true, ...
        'MaxModelsPerNode',    1, ...
        'KpiConfigPolicy',     "per_model", ...
        'DetectConfigPolicy',  "edge_tight", ...
        'AdScenario',          "broad", ...
        'ScopeLabel',          "balanced", ...
        'ScopeOverrides',      struct(), ...
        'ErrorLog',            "error_node_ratio_du_per_cu.log" );

    % ---------- aliases (snake → camel) ----------
    alias = {
        'du_per_cu_values','DuPerCUValues'
        'num_nearRT','NumNearRT'
        'cu_per_nrt','CUPerNRT'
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
        src = alias{i,1}; dst = alias{i,2};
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

    % ---------- normalize types ----------
    toStr = @(x) string(x);
    opts.SeedFile           = toStr(opts.SeedFile);
    opts.KpiConfigPolicy    = toStr(opts.KpiConfigPolicy);
    opts.DetectConfigPolicy = toStr(opts.DetectConfigPolicy);
    opts.AdScenario         = toStr(opts.AdScenario);
    opts.ScopeLabel         = toStr(opts.ScopeLabel);
    if ~islogical(opts.DuKpiAtCu), opts.DuKpiAtCu = logical(opts.DuKpiAtCu); end

    % Accept DuPerCUValues as numeric or as a string expression (e.g., "1:12")
    opts.DuPerCUValues = parseNumericVector(opts.DuPerCUValues);

    % ---------- validate values ----------
    if ~(isscalar(opts.NumNearRT) && isfinite(opts.NumNearRT) && opts.NumNearRT >= 1 && floor(opts.NumNearRT)==opts.NumNearRT)
        error('opts.NumNearRT must be a positive integer.');
    end
    if ~(isscalar(opts.CUPerNRT) && isfinite(opts.CUPerNRT) && opts.CUPerNRT >= 1 && floor(opts.CUPerNRT)==opts.CUPerNRT)
        error('opts.CUPerNRT must be a positive integer.');
    end
    if ~(isscalar(opts.PerfFrac) && isfinite(opts.PerfFrac) && opts.PerfFrac >= 0)
        error('opts.PerfFrac must be a nonnegative scalar.');
    end
    if ~(isscalar(opts.CpuFrac) && isfinite(opts.CpuFrac) && opts.CpuFrac >= 0)
        error('opts.CpuFrac must be a nonnegative scalar.');
    end
    if opts.PerfFrac + opts.CpuFrac > 1 + 1e-12
        error('PerfFrac + CpuFrac must be <= 1.');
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

    % ---------- select DU-per-CU by index ----------
    du_list = opts.DuPerCUValues(:).';
    if isempty(du_list) || ~all(isfinite(du_list)) || ~all(du_list>0)
        error('DuPerCUValues must be a nonempty vector of positive numbers.');
    end
    if du_idx < 1 || du_idx > numel(du_list)
        error('du_idx must be in [1, %d].', numel(du_list));
    end
    du_per_cu = du_list(du_idx);

    % Round guard (algo also guards, but echo here for clarity)
    actual_du_per_cu = max(1, round(du_per_cu));
    if actual_du_per_cu ~= du_per_cu
        warning('call_node_ratio_du_per_cu:roundDU', ...
                'du_per_cu=%.4g rounded to %d for this sweep.', du_per_cu, actual_du_per_cu);
        du_per_cu = actual_du_per_cu;
    end

    perf_frac = opts.PerfFrac;
    cpu_frac  = opts.CpuFrac;
    req_frac  = 1 - perf_frac - cpu_frac;

    % ---------- echo configuration ----------
    try ov_str = jsonencode(opts.ScopeOverrides); catch, ov_str = '<struct>'; end
    fprintf('=== Node-ratio sweep | DU/CU index %d of %d | duCU=%d ===\n', du_idx, numel(du_list), du_per_cu);
    fprintf('Fixed ratios: numNearRT=%d, cuNR=%d  | Weights: perf=%.2f cpu=%.2f req=%.2f | runs=%d\n', ...
            opts.NumNearRT, opts.CUPerNRT, perf_frac, cpu_frac, req_frac, opts.NumRuns);
    fprintf(['Config | budget=%.3g | du_kpi_at_cu=%d | max_models_per_node=%d | ', ...
             'kpi=%s | detect=%s | ad=%s | scope=%s | seedFile=%s\n'], ...
            opts.BaseWeightBudget, opts.DuKpiAtCu, opts.MaxModelsPerNode, ...
            opts.KpiConfigPolicy, opts.DetectConfigPolicy, opts.AdScenario, ...
            opts.ScopeLabel, opts.SeedFile);
    fprintf('Scope overrides: %s\n', ov_str);

    % ---------- seeds ----------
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

    % ---------- run loop ----------
    errLog = char(opts.ErrorLog);   % fopen compatibility

    for runIdx = 1:opts.NumRuns
        rngSeed = seeds(runIdx);

        fprintf('  Run %2d/%2d | seed=%8d | duCU=%d -> ', runIdx, opts.NumRuns, rngSeed, du_per_cu);
        try
            algo_node_ratio_du_per_cu( ...
                rngSeed, ...
                perf_frac, cpu_frac, opts.BaseWeightBudget, ...
                opts.NumNearRT, opts.CUPerNRT, du_per_cu, ...
                opts.DuKpiAtCu, opts.MaxModelsPerNode, opts.KpiConfigPolicy, opts.DetectConfigPolicy, opts.AdScenario, ...
                opts.ScopeLabel, opts.ScopeOverrides);

            fprintf("done.\n");

        catch ME
            fprintf("FAILED!\n");
            % UTC timestamp w/ millis
            ts = datetime('now','TimeZone','UTC','Format','yyyy-MM-dd HH:mm:ss.SSS');
            line = sprintf('%sZ | du_idx=%d/%d duCU=%d seed=%d | scope=%s | error=%s\n', ...
                           char(ts), du_idx, numel(du_list), du_per_cu, rngSeed, ...
                           string(opts.ScopeLabel), ME.message);
            append_line(errLog, line);

            % Optional extended trace:
            % extLog = 'node_ratio_du_per_cu_errors.ext.log';
            % append_line(extLog, sprintf('STACKTRACE | %s\n%s\n', char(ts), getReport(ME,'extended','hyperlinks','off')));
        end
    end

    fprintf('=== Completed DU/CU index %d (duCU=%d) | perf=%.2f cpu=%.2f req=%.2f ===\n', ...
            du_idx, du_per_cu, perf_frac, cpu_frac, req_frac);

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

    function v = parseNumericVector(x)
        % Accept numeric, string, or char expressions (e.g., "1:12" or "[1 2 3]")
        if isnumeric(x)
            v = x;
            return;
        end
        if isstring(x) || ischar(x)
            try
                v = str2num(char(x)); %#ok<ST2NM>
            catch
                v = [];
            end
            if isempty(v) || ~isnumeric(v)
                error('Could not parse DuPerCUValues="%s" into a numeric vector.', string(x));
            end
            return;
        end
        error('DuPerCUValues must be numeric or a parseable string expression.');
    end
end
