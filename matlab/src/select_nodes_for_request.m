function [nodes, meta] = select_nodes_for_request(p, topo, H, scopeConfig, omega)
%SELECT_NODES_FOR_REQUEST
% Decide which nodes a *single request* should apply to (its scope).
%
% HOW TO CALL (from generate_scoped_requests):
%   H = build_hierarchy_index(topo);      % topo = FULL/ORIGINAL topology
%   [nodes, meta] = select_nodes_for_request(p, topo, H, scopeConfig, omega);
%     • p           : one req_profile (fields .name, .latencyRanges, .accRange, .f1Range)
%     • topo        : full/original topology struct
%     • H           : hierarchy index from build_hierarchy_index(topo)
%     • scopeConfig : from make_scope_config() – honors:
%         - .mode_policy ∈ {'global','per_profile_fixed','per_profile_weighted'}
%         - .global_mode  (used if .mode_policy == 'global')
%         - .by_profile.<key> (anchor, include flags, n_cu/n_du, mode or mode_weights)
%         - .multi_subtree.{K,root_level,dedup}
%         - .sparse.{nNodes,prefer_level}
%     • omega       : OPTIONAL KPI source map M×D; used only if you enable any KPI-bias later
%
% IMPORTANT:
%   • No "active" filtering here; scoping considers the FULL topology.
%   • RNG reproducibility: this function uses rand/randperm only. With a
%     fixed RNG seed at program start, selections are deterministic.
%
% Supported scope *modes* (picked per request using scopeConfig.mode_policy):
%   'subtree'        – one connected scope within a near-RT domain
%   'multi_subtree'  – union of K subtrees; root level configurable (CU/NR/DU/follow_profile)
%   'sparse'         – n individual nodes (often DUs)
%   'whole_topology' – all nodes in the topology (1..N)
%
% Output
%   nodes  – row vector of node IDs in the scope (can be empty)
%   meta   – struct with traceability:
%              .effective_mode : "subtree"|"multi_subtree"|"sparse"|"whole_topology"
%              .anchor_type    : string array of root types used
%              .anchor_node    : double row vector of chosen anchor node ids
%              .anchor_nr      : double row vector of NR ids (domains) used
% ------------------------------------------------------------------------------


    % Per-profile config (anchor prefs, include flags, n_cu/n_du, etc.)
    profCfg = get_profile_cfg(scopeConfig, getfield_default(p,'name',''));

    % Decide effective mode for THIS request (global/fixed/weighted)
    mode = resolve_effective_mode(scopeConfig, profCfg);

    % Prepare meta
    meta = struct('effective_mode', string(mode), ...
                  'anchor_type',   strings(0,1), ...
                  'anchor_node',   zeros(1,0), ...
                  'anchor_nr',     zeros(1,0));

    switch mode
        case "whole_topology"
            % WHOLE TOPOLOGY: one request covers everything.
            nodes = 1:topo.N;
            nodes = nodes(:).';  % row vector, for consistency
            meta.anchor_type = "GLOBAL";
            % anchor_node/anchor_nr remain empty
            return;

        case "subtree"
            [atype, anode, domainNR] = choose_anchor(topo, H, profCfg, omega);
            % Guard: domainNR could be 0 if a custom topo breaks mapping. Fallback to any NR.
            if isempty(domainNR) || domainNR==0
                if ~isempty(H.levelIndices.nr)
                    domainNR = H.levelIndices.nr(1);
                else
                    nodes = 1:topo.N; % pathological topo; better than erroring
                    meta.anchor_type = "GLOBAL";
                    return;
                end
            end
            meta.anchor_type = string(atype);
            meta.anchor_node = anode;
            meta.anchor_nr   = domainNR;
            nodes = grow_subtree(atype, anode, domainNR, topo, H, profCfg);

        case "multi_subtree"
            % Union K subtrees. Prefer *per-profile* knobs when present; else global defaults.
            ms  = getfield_default(scopeConfig, 'multi_subtree', struct());

            % --- NEW: read per-profile nested overrides first ---
            if isfield(profCfg,'multi_subtree') && isstruct(profCfg.multi_subtree)
                K_src          = getfield_default(profCfg.multi_subtree, 'K',          getfield_default(ms,'K',2));
                root_level_src = getfield_default(profCfg.multi_subtree, 'root_level', getfield_default(ms,'root_level','CU'));
                dedup_src      = getfield_default(profCfg.multi_subtree, 'dedup',      getfield_default(ms,'dedup','auto'));
            else
                K_src          = getfield_default(profCfg, 'K',          getfield_default(ms,'K',2));
                root_level_src = getfield_default(profCfg, 'root_level', getfield_default(ms,'root_level','CU'));
                dedup_src      = getfield_default(profCfg, 'dedup',      getfield_default(ms,'dedup','auto'));
            end


            K   = clamp_int(K_src, 1, topo.N);
            rlv = upper(string(root_level_src));    % 'CU'|'NR'|'DU'|'FOLLOW_PROFILE'

            % >>> guard to avoid nonRT RIC as a anchor <<<
            if rlv == "NONRT"
                rlv = "NR";
            end

            ddp = lower(string(dedup_src));         % 'auto'|'by_cu'|'by_nr'|'by_du'|'none'

            % If dedup='auto' and root_level is concrete, resolve here; for FOLLOW_PROFILE
            % we'll (re)resolve per pick below.
            if ddp == "auto" && rlv ~= "FOLLOW_PROFILE"
                switch rlv
                    case "CU", ddp = "by_cu";
                    case "NR", ddp = "by_nr";
                    case "DU", ddp = "by_cu";   % avoid same CU twice via different DUs
                    otherwise,  ddp = "by_cu";
                end
            end

            nodes = [];
            used_cu = false(1, topo.N);
            used_nr = false(1, topo.N);
            used_du = false(1, topo.N);

            % Meta accumulators (one per root)
            a_types = strings(0,1);
            a_nodes = zeros(1,0);
            a_nrs   = zeros(1,0);

            picks = 0;
            while picks < K
                root_type = rlv;
                atype = []; anode = []; domainNR = [];

                if rlv == "FOLLOW_PROFILE"
                    % Let profile anchor drive the root type this iteration
                    [atype, anode, domainNR] = choose_anchor(topo, H, profCfg, omega);
                    % Guard: ensure we have a domain
                    if isempty(domainNR) || domainNR==0
                        if ~isempty(H.levelIndices.nr), domainNR = H.levelIndices.nr(1); end
                    end
                    root_type = upper(string(atype));
                end

                % >>> guard to avoid nonRT RIC as a root <<<
                if root_type == "NONRT"
                    root_type = "NR";
                end

                % Resolve a *per-pick* dedup policy when FOLLOW_PROFILE + auto
                ddp_pick = ddp;
                if (rlv == "FOLLOW_PROFILE") && (ddp == "auto")
                    switch root_type
                        case "NR", ddp_pick = "by_nr";
                        otherwise, ddp_pick = "by_cu";  % CU or DU
                    end
                end

                switch root_type
                    case "NR"
                        % Candidate NRs to consider (dedup by NR if requested)
                        nrs = H.levelIndices.nr;
                        if ddp_pick == "by_nr"
                            nrs = nrs(~used_nr(nrs));
                        end
                        if isempty(nrs), break; end
                        nr = nrs(randi(numel(nrs)));

                        % Mark dedup & grow
                        used_nr(nr) = true;
                        nodes_k = grow_subtree('NR', nr, nr, topo, H, profCfg);

                        a_types(end+1,1) = "NR"; %#ok<AGROW>
                        a_nodes(end+1)   = nr;   %#ok<AGROW>
                        a_nrs(end+1)     = nr;   %#ok<AGROW>

                    case "CU"
                        % Candidate CUs (dedup by CU if requested)
                        cus = H.levelIndices.cu;
                        if ddp_pick == "by_cu"
                            cus = cus(~used_cu(cus));
                        end
                        if isempty(cus), break; end
                        cu = cus(randi(numel(cus)));
                        nr = H.nr_of_cu(cu);
                        if isempty(nr) || nr==0
                            % Fallback: pick any NR to define domain (should be rare)
                            if ~isempty(H.levelIndices.nr), nr = H.levelIndices.nr(1); end
                        end
                        used_cu(cu) = true;

                        nodes_k = grow_subtree('CU', cu, nr, topo, H, profCfg);

                        a_types(end+1,1) = "CU"; %#ok<AGROW>
                        a_nodes(end+1)   = cu;   %#ok<AGROW>
                        a_nrs(end+1)     = nr;   %#ok<AGROW>

                    case "DU"
                        % Candidate DUs; default dedup is by CU to avoid doubling same subtree
                        dus = H.levelIndices.du;
                        cu_of_du = H.cu_of_du(dus);
                        keep = cu_of_du > 0;                 % guard bad/unknown parents
                        if ddp_pick == "by_cu"
                            keep(keep) = ~used_cu(cu_of_du(keep));
                        elseif ddp_pick == "by_du"
                            keep(keep) = ~used_du(dus(keep));
                        end
                        dus = dus(keep);


                        if isempty(dus), break; end

                        du = dus(randi(numel(dus)));
                        cu = H.cu_of_du(du);
                        nr = H.nr_of_du(du);
                        if isempty(nr) || nr==0
                            if ~isempty(H.levelIndices.nr), nr = H.levelIndices.nr(1); end
                        end

                        used_du(du) = true;
                        if ddp_pick == "by_cu" && cu>0
                            used_cu(cu) = true;
                        end

                        nodes_k = grow_subtree('DU', du, nr, topo, H, profCfg);

                        a_types(end+1,1) = "DU";
                        a_nodes(end+1)   = du;
                        a_nrs(end+1)     = nr;

                    otherwise
                        error('multi_subtree: unknown root_level "%s"', rlv);
                end

                nodes = union(nodes, nodes_k);
                picks = picks + 1;
            end

            % Fill meta
            meta.anchor_type = a_types;
            meta.anchor_node = a_nodes;
            meta.anchor_nr   = a_nrs;

        case "sparse"
            % Pick n individual nodes (often DUs), typically within one domain

            % Resolve the scope-level sparse fallback once, the same way
            % the multi_subtree case resolves `ms` — a missing
            % scopeConfig.sparse must not crash even when a profile's own
            % nested sparse block already supplies the real answer.
            sp = getfield_default(scopeConfig, 'sparse', struct());

            % --- nested-aware per-profile sparse knobs ---
            if isfield(profCfg,'sparse') && isstruct(profCfg.sparse)
                nNodes      = clamp_int(getfield_default(profCfg.sparse,'nNodes',      getfield_default(sp,'nNodes',5)), 1, topo.N);
                preferLevel = upper(string(getfield_default(profCfg.sparse,'prefer_level', getfield_default(sp,'prefer_level','DU'))));
            else
                nNodes      = clamp_int(getfield_default(profCfg,'nNodes',      getfield_default(sp,'nNodes',5)), 1, topo.N);
                preferLevel = upper(string(getfield_default(profCfg,'prefer_level', getfield_default(sp,'prefer_level','DU'))));
            end


            % Pick an anchor to select a domain (for locality)
            [atype, anode, domainNR] = choose_anchor(topo, H, profCfg, omega);
            % Guard: domainNR could be 0 (unexpected); fall back to any NR
            if isempty(domainNR) || domainNR==0
                if ~isempty(H.levelIndices.nr)
                    domainNR = H.levelIndices.nr(1);
                else
                    domainNR = 0; % no NR present; we'll handle below
                end
            end
            meta.anchor_type = string(atype);
            meta.anchor_node = anode;
            meta.anchor_nr   = domainNR;

            % Base candidates: members of the NR domain (CUs ∪ DUs).
            cands = [];
            if domainNR > 0
                cands = domain_members(domainNR, H);
            end

            % IMPORTANT: If prefer_level is 'NR' or 'NONRT', include those too.
            %   - NR preference → candidate is the domain NR itself
            %   - NONRT preference → candidate is the single NON-RT node
            switch preferLevel
                case "NR"
                    cands = union(cands, domainNR);
                case "NONRT"
                    if isfield(H,'nonrt_id') && ~isempty(H.nonrt_id)
                        cands = union(cands, H.nonrt_id);
                    else
                        cands = union(cands, H.levelIndices.nonrt);
                    end
                otherwise
                    % keep cands as CU/DU members
            end

            % Now filter by requested level (DU/CU/NR/NONRT/ANY)
            cands = filter_by_level(cands, preferLevel, H);

            if isempty(cands)
                nodes = [];  % nothing to do
            else
                nodes = randsample_no_replace(cands, nNodes);
            end

        otherwise
            error('Unknown effective mode "%s"', mode);
    end
end



% ======================================================================
% =============== Helper: resolve mode per request =====================
% ======================================================================
function mode = resolve_effective_mode(scopeConfig, profCfg)
% Decide which mode this particular request should use, based on:
%   - scopeConfig.mode_policy
%   - scopeConfig.global_mode (when policy == 'global')
%   - profCfg.mode (when policy == 'per_profile_fixed')
%   - profCfg.mode_weights (when policy == 'per_profile_weighted')

    policy = lower(string(getfield_default(scopeConfig,'mode_policy','global')));
    switch policy
        case "global"
            mode = lower(string(getfield_default(scopeConfig,'global_mode','subtree')));

        case "per_profile_fixed"
            if isfield(profCfg,'mode') && ~isempty(profCfg.mode)
                mode = lower(string(profCfg.mode));
            else
                % Reasonable fallback if profile forgot to define a fixed mode
                mode = "subtree";
            end

        case "per_profile_weighted"
            if isfield(profCfg,'mode_weights') && ~isempty(profCfg.mode_weights)
                % Turn struct of weights into parallel lists
                wnames = fieldnames(profCfg.mode_weights);
                wvals  = zeros(1, numel(wnames));
                for i=1:numel(wnames)
                    wvals(i) = double(profCfg.mode_weights.(wnames{i}));
                end
                if all(wvals <= 0)
                    mode = "subtree";
                else
                    idx = weighted_pick(wvals);
                    mode = lower(string(wnames{idx}));
                end
            else
                mode = "subtree";
            end

        otherwise
            error('Unknown scopeConfig.mode_policy "%s"', policy);
    end
end



% ======================================================================
% ======= Helper: choose_anchor (type+node+domain) with defaults ========
% ======================================================================
function [atype, anode, nr] = choose_anchor(topo, H, profCfg, omega)
%CHOOSE_ANCHOR
% Decide (a) anchor TYPE ('DU'|'CU'|'NR'|'NONRT'),
%        (b) specific anchor NODE ID,
%        (c) which near-RT domain (nr) we'll work in.
%
% NOTE: We do NOT filter by "active" state here; we sample from all nodes.

    % 1) Decide anchor TYPE
    a = getfield_default(profCfg,'anchor', struct('mode','weighted', ...
                          'weights', default_anchor_weights()));

    switch lower(string(getfield_default(a,'mode','weighted')))
        case "fixed"
            atype = upper(string(getfield_default(a,'type','CU')));

        case "weighted"
            w = getfield_default(a,'weights', struct());
            weightVec = [getfield_default(w,'DU',0), getfield_default(w,'CU',0), ...
                         getfield_default(w,'NR',0), getfield_default(w,'NONRT',0)];
            if sum(weightVec) <= 0
                w0 = default_anchor_weights();
                weightVec = [w0.DU, w0.CU, w0.NR, w0.NONRT];  % generic fallback
            end
            types = {'DU','CU','NR','NONRT'};
            atype = types{weighted_pick(weightVec)};

        case "auto"
            % Minimal heuristic: if KPI sources concentrate at DUs vs CUs,
            % bias DU vs CU. Else fall back to CU.
            if ~isempty(omega) && size(omega,2) == topo.N
                lvl = topo.level(:).';
                cntDU = sum(any(omega(:, lvl==4),1));
                cntCU = sum(any(omega(:, lvl==3),1));
                if cntCU > cntDU
                    atype = 'CU';
                else
                    atype = 'DU';
                end
            else
                atype = 'CU';
            end



        otherwise
            error('Unknown anchor.mode "%s"', a.mode);
    end

    % 2) Choose an actual anchor NODE and resolve its near-RT domain.
    % Cascade DU -> CU -> NR -> NONRT, starting from the tier picked in
    % step 1, so an empty tier falls through to the next one instead of
    % giving up on the anchor-type preference entirely. (Reassigning the
    % switch variable inside its own case does not re-enter the switch in
    % MATLAB, so a plain switch here would silently skip straight to the
    % "any node" fallback below on the very first empty tier — confirmed
    % empirically: forcing an empty DU tier resolved as CU/NR/NONRT in
    % proportion to their raw topology counts, not ~100% CU as the
    % per-branch "if isempty, try CU" comments implied.)
    tier_order = {'DU','CU','NR','NONRT'};
    start_idx = find(strcmp(tier_order, atype), 1);
    if isempty(start_idx), start_idx = 1; end

    cands = [];
    for ti = start_idx:numel(tier_order)
        switch tier_order{ti}
            case 'DU',    c = H.levelIndices.du;
            case 'CU',    c = H.levelIndices.cu;
            case 'NR',    c = H.levelIndices.nr;
            case 'NONRT', c = H.levelIndices.nonrt;  % usually one node
        end
        if ~isempty(c)
            atype = tier_order{ti};
            cands = c;
            break;
        end
    end

    if isempty(cands)
        % Last resort: no tier in the cascade had a candidate at all.
        cands = 1:topo.N;
        anode = cands(randi(numel(cands)));
        lvl = topo.level(anode);
        types = {'NONRT','NR','CU','DU'};
        atype = types{lvl};
    else
        anode = cands(randi(numel(cands)));
    end

    % 3) Resolve the near-RT domain 'nr'
    switch atype
        case 'DU'
            nr = H.nr_of_du(anode);
        case 'CU'
            nr = H.nr_of_cu(anode);
        case 'NR'
            nr = anode;
        case 'NONRT'
            % pick any near-RT to define a domain
            nr_cands = H.levelIndices.nr;
            if ~isempty(nr_cands)
                nr = nr_cands(randi(numel(nr_cands)));
            else
                nr = 0; % unusual topology; let caller guard
            end
    end
end



% ======================================================================
% ======== Helper: grow a connected subtree within one NR domain ========
% ======================================================================
function nodes = grow_subtree(anchorType, anchorNode, domainNR, topo, H, profCfg)
%GROW_SUBTREE  Build a connected scope inside one near-RT domain.
%
% Honors per-profile knobs:
%   .full_domain   – if true, take *all* CUs and DUs under domainNR
%   .include_nr    – include the near-RT node itself
%   .include_cu    – include selected CUs (seed CU and siblings)
%   .include_nonrt – optionally include non-RT node
%   .n_cu, .n_du   – [min,max] ranges to draw (#CUs, #DUs) if not full_domain
%
% NOTE: No "active" filtering here; we select from the full topology.

    incNR    = getfield_default(profCfg,'include_nr',    strcmp(anchorType,'NR'));
    incCU    = getfield_default(profCfg,'include_cu',    any(strcmp(anchorType,{'CU','DU'})));
    incNONRT = getfield_default(profCfg,'include_nonrt', false);
    fullDom  = getfield_default(profCfg,'full_domain',   false);
    rngCU    = getfield_default(profCfg,'n_cu', default_n_cu_range());
    rngDU    = getfield_default(profCfg,'n_du', default_n_du_range());

    domain_cus = H.CUs_in_NR{domainNR};
    domain_dus = H.DUs_in_NR{domainNR};

    nodes = [];

    % Include parent-ish nodes if desired
    if incNONRT, nodes = union(nodes, H.levelIndices.nonrt); end
    if incNR,    nodes = union(nodes, domainNR);            end

    if fullDom
        % Entire domain: all CUs + all DUs under the NR
        nodes = union(nodes, domain_cus);
        nodes = union(nodes, domain_dus);
        % Ensure CU of anchor DU (already included if domain_cus non-empty)
        if strcmp(anchorType,'DU') && incCU
            nodes = union(nodes, H.cu_of_du(anchorNode));
        end
        return;
    end

    % Not full domain: pick a limited number of CUs and DUs
    % Seed CU decision based on anchor
    cu_seed = [];
    switch anchorType
        case 'DU'
            cu_seed = H.cu_of_du(anchorNode);
        case 'CU'
            cu_seed = anchorNode;
        case 'NR'
            if ~isempty(domain_cus)
                cu_seed = domain_cus(randi(numel(domain_cus)));
            end
        case 'NONRT'
            if ~isempty(domain_cus)
                cu_seed = domain_cus(randi(numel(domain_cus)));
            end
    end

    % Add CU(s) if requested
    if incCU && ~isempty(cu_seed) && cu_seed>0
        nodes = union(nodes, cu_seed);
    end

    % Decide total #CUs (clamped by availability)
    target_nCU = clamp_int(round_between(rngCU), 0, numel(domain_cus));
    cu_order   = unique([cu_seed, setdiff(domain_cus, cu_seed, 'stable')], 'stable');
    cu_pick    = cu_order(1:min(target_nCU, numel(cu_order)));
    if incCU
        nodes = union(nodes, cu_pick);
    end

    % Distribute DUs roughly evenly across chosen CUs
    target_nDU_total = clamp_int(round_between(rngDU), 0, numel(domain_dus));
    dus_picked = [];
    if ~isempty(cu_pick)
        for cu = cu_pick
            dus_here = H.DUs_in_CU{cu};
            if isempty(dus_here), continue; end
            remaining = target_nDU_total - numel(dus_picked);
            if remaining <= 0, break; end
            take = min(ceil(remaining / max(1, numel(cu_pick))), numel(dus_here));
            dus_sel = dus_here(randperm(numel(dus_here), take));
            dus_picked = union(dus_picked, dus_sel);
        end
    end

    % If still short, fill from remaining domain DUs
    if numel(dus_picked) < target_nDU_total
        more = setdiff(domain_dus, dus_picked, 'stable');
        need = target_nDU_total - numel(dus_picked);
        if ~isempty(more)
            dus_picked = union(dus_picked, more(1:min(need, numel(more))));
        end
    end

    nodes = union(nodes, dus_picked);

    % Ensure CU of any included DU is present if incCU is true
    % if incCU && ~isempty(dus_picked)
    %     nodes = union(nodes, H.cu_of_du(dus_picked));
    % end
    if incCU && ~isempty(dus_picked)
        cup = H.cu_of_du(dus_picked);
        cup = cup(cup > 0);              % avoid adding 0
        nodes = union(nodes, cup);
    end

end



% ======================================================================
% ============= Helper: Resolve per-profile scoping config =============
% ======================================================================
function profCfg = get_profile_cfg(scopeConfig, profileName)
%GET_PROFILE_CFG  Resolve per-profile scoping config with safe defaults.
%
% Pulls scopeConfig.by_profile.(<profileName>) if present (case/space/hyphen
% insensitive). Falls back to generic defaults. Also fills common knobs
% for 'multi_subtree' (K, root_level, dedup) and 'sparse' (nNodes, prefer_level)
% from scopeConfig.* if the profile lacks them.

    % --- Base generic defaults (used if no name match) ---
    profCfg = struct();
    profCfg.anchor = struct( ...
        'mode','weighted', ...
        'weights', default_anchor_weights());
    profCfg.include_nr    = false;
    profCfg.include_cu    = true;
    profCfg.include_nonrt = false;
    profCfg.full_domain   = false;
    profCfg.n_cu = default_n_cu_range();
    profCfg.n_du = default_n_du_range();

    % --- Try matching by name ---
    if isfield(scopeConfig,'by_profile') && isstruct(scopeConfig.by_profile)
        key = normalize_name(profileName);
        fns = fieldnames(scopeConfig.by_profile);
        for i = 1:numel(fns)
            if strcmp(normalize_name(fns{i}), key)
                profCfg = scopeConfig.by_profile.(fns{i});
                break;
            end
        end
    end

    % --- Fill mode-specific knobs from global defaults if missing ---
    if isfield(scopeConfig,'multi_subtree')
        if ~isfield(profCfg,'K')
            profCfg.K = getfield_default(scopeConfig.multi_subtree,'K',2);
        end
        if ~isfield(profCfg,'root_level')
            profCfg.root_level = getfield_default(scopeConfig.multi_subtree,'root_level','CU');
        end
        if ~isfield(profCfg,'dedup')
            profCfg.dedup = getfield_default(scopeConfig.multi_subtree,'dedup','auto');
        end
    end
    if isfield(scopeConfig,'sparse')
        if ~isfield(profCfg,'nNodes')
            profCfg.nNodes = getfield_default(scopeConfig.sparse,'nNodes',5);
        end
        if ~isfield(profCfg,'prefer_level')
            profCfg.prefer_level = getfield_default(scopeConfig.sparse,'prefer_level','DU');
        end
    end
end



% ======================================================================
% ========================== Utility functions ==========================
% ======================================================================
function out = getfield_default(s, f, def)
    if isstruct(s) && isfield(s, f) && ~isempty(s.(f))
        out = s.(f);
    else
        out = def;
    end
end

% Single source of truth for the generic per-profile scoping defaults —
% used both by get_profile_cfg (when a profile has no by_profile match)
% and by grow_subtree/choose_anchor (when a matched profile omits one of
% these fields). Previously each of the three sites hardcoded its own
% copy of these same literals, which stayed consistent only by coincidence.
function w = default_anchor_weights()
    w = struct('DU',0.4,'CU',0.4,'NR',0.2,'NONRT',0.0);
end

function rng = default_n_cu_range()
    rng = [1 2];
end

function rng = default_n_du_range()
    rng = [3 8];
end

function k = weighted_pick(w)
    % Sample index proportional to weights w
    w = double(w(:)');
    if all(w<=0), w = ones(size(w)); end
    c = cumsum(w / sum(w));
    r = rand();
    k = find(r <= c, 1, 'first');
end

function x = clamp_int(x, a, b)
    x = max(a, min(b, round(x)));
end

function x = round_between(rng)
    % rng = [min max]; returns a random real in [min,max]
    if numel(rng)~=2, error('range must be [min max]'); end
    lo = rng(1); hi = rng(2);
    if hi < lo, [lo,hi] = deal(hi,lo); end
    x = lo + (hi-lo) * rand();
end

function arr = filter_by_level(cands, levelName, H)
    switch upper(string(levelName))
        case "DU",     arr = intersect(cands, H.levelIndices.du,    'stable');
        case "CU",     arr = intersect(cands, H.levelIndices.cu,    'stable');
        case "NR",     arr = intersect(cands, H.levelIndices.nr,    'stable');
        case "NONRT",  arr = intersect(cands, H.levelIndices.nonrt, 'stable');
        otherwise,     arr = cands; % 'ANY'
    end
end

function nodes = domain_members(nr, H)
    % Members of a near-RT domain (CUs ∪ DUs). NR itself is *not* included here.
    nodes = union(H.CUs_in_NR{nr}, H.DUs_in_NR{nr});
end

function sel = randsample_no_replace(pool, k)
    if isempty(pool) || k<=0
        sel = [];
        return;
    end
    k = min(k, numel(pool));
    rp = randperm(numel(pool), k);
    sel = pool(rp);
end

function s = normalize_name(s)
    if isempty(s), s = ''; return; end
    s = lower(string(s));
    s = regexprep(s, '[\s_\-]+', '');  % drop spaces/underscores/hyphens
end
