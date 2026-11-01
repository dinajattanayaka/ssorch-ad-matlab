function scope_config = pick_scope(label, varargin)
%PICK_SCOPE  Convenience wrapper for make_scope_config presets.
%
%  scope_config = pick_scope(label)
%  scope_config = pick_scope(label, overrides)
%  scope_config = pick_scope(label, overrides, topo)
%  scope_config = pick_scope(label, [], topo)
%
%  Purpose
%    Make it trivial to pick a scoping preset for your w1/w2/w3 sweeps
%    (or any run), without repeating long override structs everywhere.
%
%  Inputs
%    label      (char/string) – friendly name (case-insensitive):
%                 'balanced'           → per_profile_weighted
%                                        (production default; matches the
%                                        paper's Table 6)
%                 'global_subtree'     → global subtree mode for all requests
%                 'sparse_du_canaries' → global sparse mode (DU canaries)
%                 'cu_campaigns_k3'    → global multi_subtree, root=CU, K=3,
%                                        dedup by_cu, uniformly across profiles
%                 'whole_topology'     → global whole_topology
%
%    overrides (struct, optional) – fields to override inside the chosen preset,
%                e.g. struct('multi_subtree', struct('K', 4))
%                or struct('by_profile', struct('deepanalytics', struct('full_domain', false)))
%
%    topo      (struct, optional) – FULL topology. If provided, we will
%                clamp multi_subtree.K to the available number of roots:
%                min(K, numNR) when root_level='NR', or min(K, numCU) for 'CU'.
%                If root_level='FOLLOW_PROFILE', we clamp to the sum of
%                available (NR + CU + DU) candidates (conservative, safe).
%
%  Output
%    scope_config (struct) – the final config returned by make_scope_config,
%                with meta.name set to *label* (for run_summary logging).
%
%  Notes
%    • This is a small routing layer. All the heavy lifting is still in
%      make_scope_config(preset, overrides).
%    • If you want to add more aliases, just extend the switch below.
%    • This function assumes your selector (downstream) will normalize any
%      per-profile mode_weights and gracefully handle sum==0 (fallback).
%
% ------------------------------------------------------------------------------

    % ---------- Parse optional inputs ----------
    overrides = struct();
    topo = [];
    if numel(varargin) >= 1 && ~isempty(varargin{1})
        overrides = varargin{1};
    end
    if numel(varargin) >= 2 && ~isempty(varargin{2})
        topo = varargin{2};
    end

    label = string(lower(strtrim(label)));

    % ---------- Route label → preset ----------
    switch label
        case "balanced"
            preset = "per_profile_weighted";

        case "global_subtree"
            preset = "global_subtree";

        case "sparse_du_canaries"
            preset = "global_sparse_du_canaries";

        case "cu_campaigns_k3"
            preset = "global_multi_subtree_cu_K3";

        case "whole_topology"
            preset = "global_whole_topology";

        otherwise
            error('pick_scope:unknown_label', ...
                  'Unknown label "%s". Try: balanced | global_subtree | sparse_du_canaries | cu_campaigns_k3 | whole_topology', label);
    end

    % ---------- Ask make_scope_config for the config ----------
    scope_config = make_scope_config(preset, overrides);

    % ---------- Optional: clamp K to topology if provided ----------
    if ~isempty(topo) && isfield(scope_config, 'multi_subtree') && isstruct(scope_config.multi_subtree)
        ms = scope_config.multi_subtree;
        if isfield(ms, 'K') && ~isempty(ms.K) && isnumeric(ms.K) && isscalar(ms.K)
            % How many roots exist for the selected root_level?
            root_level = "CU";
            if isfield(ms,'root_level') && ~isempty(ms.root_level)
                root_level = string(upper(ms.root_level));
            end

            % Count candidates by level (full topology; not filtered by "active")
            lvl = topo.level(:);
            numNR = sum(lvl == 2);
            numCU = sum(lvl == 3);
            numDU = sum(lvl == 4);

            switch root_level
                case "NR"
                    maxK = numNR;
                case "CU"
                    maxK = numCU;
                case "DU"
                    maxK = numDU;
                otherwise
                    % FOLLOW_PROFILE (or unknown) → conservative safe clamp:
                    % allow up to the total number of eligible roots across NR/CU/DU.
                    maxK = numNR + numCU + numDU;
            end

            if maxK > 0
                scope_config.multi_subtree.K = min(ms.K, maxK);
            end
        end
    end

    % ---------- Also clamp per-profile multi_subtree K (if present) ----------
    if ~isempty(topo) && isfield(scope_config,'by_profile') && isstruct(scope_config.by_profile)
        % Count candidates by level (full topology; not filtered by "active")
        lvl  = topo.level(:);
        numNR = sum(lvl == 2);
        numCU = sum(lvl == 3);
        numDU = sum(lvl == 4);

        profs = fieldnames(scope_config.by_profile);
        for ii = 1:numel(profs)
            p = scope_config.by_profile.(profs{ii});
            if isfield(p,'multi_subtree') && isstruct(p.multi_subtree)
                pm = p.multi_subtree;
                if isfield(pm,'K') && isnumeric(pm.K) && isscalar(pm.K) && pm.K >= 1
                    root_level = "CU";
                    if isfield(pm,'root_level') && ~isempty(pm.root_level)
                        root_level = string(upper(pm.root_level));
                    end
                    switch root_level
                        case "NR"
                            maxKp = numNR;
                        case "CU"
                            maxKp = numCU;
                        case "DU"
                            maxKp = numDU;
                        otherwise
                            % FOLLOW_PROFILE (or unknown) → conservative clamp:
                            % allow up to all eligible roots across NR/CU/DU.
                            maxKp = numNR + numCU + numDU;
                    end
                    if maxKp > 0
                        scope_config.by_profile.(profs{ii}).multi_subtree.K = min(pm.K, maxKp);
                    end
                end
            end
        end
    end

    % ---------- Ensure friendly name is set for logging ----------
    if ~isfield(scope_config, 'meta') || ~isstruct(scope_config.meta)
        scope_config.meta = struct();
    end
    % We intentionally set the alias as meta.name (your run_summary expects this).
    scope_config.meta.name = label;  % appears in run_summary.ScopePreset
end
