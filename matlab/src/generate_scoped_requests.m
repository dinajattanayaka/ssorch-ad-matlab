function Rq = generate_scoped_requests( ...
    topo, org, R, req_profiles, profileMix, priorityConfig, ...
    scopeConfig, omega)
%GENERATE_SCOPED_REQUESTS
% Create request thresholds that only apply to a *scoped* set of nodes.
%
% IMPORTANT CHANGE:
%   We no longer filter by "active" nodes here. Scoping considers the FULL
%   topology (`topo`). If some nodes are currently inactive, the solver is
%   free to (re)activate them as part of optimization. Use `topo_active`
%   *outside* this function only for visualization/analytics if you like.
%
% Nodes INSIDE the scope get thresholds sampled from the request's profile
% (per-level latency; global Accuracy/F1). Nodes OUTSIDE the scope inherit
% the ORIGINAL/FALLBACK thresholds from `org`. Your solver can remain
% unchanged: it just consumes `requests` as before.
%
% Supported scope modes (selected per request via scopeConfig.mode_policy):
%   'subtree'        – single connected set inside one near-RT domain
%   'multi_subtree'  – union of K subtrees (root level configurable)
%   'sparse'         – n individual nodes (often DUs)
%   'whole_topology' – all nodes in the topology (1..N)
%
% Inputs
%   topo            struct   – full/original topology; must have: .N, .level, .interfaces
%   org             struct   – .latency_threshold (N×1), .accuracy_threshold (N×1), .f1_threshold (N×1)
%   R               scalar   – total number of requests to generate
%   req_profiles    struct[] – fields:
%                                .name (char/string, optional)
%                                .latencyRanges (4×2 [min,max] per level)
%                                .accRange (1×2)
%                                .f1Range (1×2)
%   profileMix      struct[] – fields:
%                                .pIdx (index into req_profiles)
%                                .count (how many requests of that profile)
%                              sum([profileMix.count]) must equal R
%   priorityConfig  struct   – fields:
%                                .method 'uniform'|'mixture'
%                                .highFrac, .highRange, .lowRange (if mixture)
%   scopeConfig     struct   – scoping policy (see make_scope_config)
%   omega           double   – OPTIONAL KPI/source map (shape as required by your selector);
%                              passed through to `select_nodes_for_request` for KPI-biased scoping.
%
% Outputs (Rq)
%   .value, .normalized_value, .is_high
%   .lat_threshold (R×N), .acc_threshold (R×N), .f1_threshold (R×N)
%   .profile_index
%   .profile_name             % << added for easier analysis
%   .scope_mask (R×N logical), .scoped_nodes (R×1 cell of row vectors)
%   .scope_policy, .scope_global_mode, .scope_mode   % traceability of scoping decisions
%   .anchor_type, .anchor_node, .anchor_nr           % selector-provided anchors (cells)
%   .selector_meta                                   % << optional full meta per request
%
% Notes
%   • Outside-scope thresholds are set to `org.*`, so the request doesn't
%     unintentionally constrain the whole network.
%   • If you *truly* want to ignore non-scope nodes, replace org.* with
%     "non-binding" sentinels (e.g., latency=+Inf, acc=0, f1=0) instead.
%   • Signs/directions (maximize/minimize) are now *global* and NOT carried
%     in this struct. The solver should receive them as separate scalars.
% ------------------------------------------------------------------------------

    % ---------- 0) Sanity ----------
    assert(sum([profileMix.count]) == R, ...
        'Sum of profileMix.count must equal R.');
    N = topo.N;

    % Defensive checks on org shapes (prevent silent row/col flips).
    assert(isvector(org.latency_threshold) && numel(org.latency_threshold)==N, ...
        'org.latency_threshold must be N×1.');
    assert(isvector(org.accuracy_threshold) && numel(org.accuracy_threshold)==N, ...
        'org.accuracy_threshold must be N×1.');
    assert(isvector(org.f1_threshold) && numel(org.f1_threshold)==N, ...
        'org.f1_threshold must be N×1.');

    % Validate that profileMix pIdx are in range 1..numel(req_profiles)
    P = numel(req_profiles);
    assert(all(ismember([profileMix.pIdx], 1:P)), ...
        'profileMix.pIdx must be in 1..%d', P);

    % Pre-validate profile shapes & ranges (fail fast with clear messages)
    for pi = 1:P
        ptmp = req_profiles(pi);
        assert(isfield(ptmp,'latencyRanges') && isequal(size(ptmp.latencyRanges),[4,2]), ...
               'req_profiles(%d).latencyRanges must be 4×2 [min,max].', pi);
        assert(isfield(ptmp,'accRange') && numel(ptmp.accRange)==2, ...
               'req_profiles(%d).accRange must be [min,max].', pi);
        assert(isfield(ptmp,'f1Range')  && numel(ptmp.f1Range)==2,  ...
               'req_profiles(%d).f1Range must be [min,max].', pi);

        % Optional but useful: check min<=max for all ranges
        LR = ptmp.latencyRanges;
        assert(all(LR(:,2) >= LR(:,1)), ...
               'req_profiles(%d).latencyRanges: some min>max.', pi);
        assert(ptmp.accRange(2) >= ptmp.accRange(1), ...
               'req_profiles(%d).accRange: min>max.', pi);
        assert(ptmp.f1Range(2)  >= ptmp.f1Range(1), ...
               'req_profiles(%d).f1Range: min>max.', pi);
    end

    % Precompute CU↔DU↔nearRT relationships once (from FULL topo).
    % (Relies on your existing helper; not defined here by design.)
    H = build_hierarchy_index(topo);

    % ---------- 1) Priority sampling ----------
    method = lower(string(priorityConfig.method));
    switch method
        case "uniform"
            % Draw priorities i.i.d. U[0,1] then normalize (avoid divide-by-zero).
            v = rand(R,1);
            Rq.value = v;
            s = sum(v);
            if s == 0
                Rq.normalized_value = ones(R,1)/R;
            else
                Rq.normalized_value = v / s;
            end
            Rq.is_high = false(R,1);

        case "mixture"
            % Guard required fields and ranges
            assert(isfield(priorityConfig,'highFrac') && ...
                   isfield(priorityConfig,'highRange') && ...
                   isfield(priorityConfig,'lowRange'), ...
                   'priorityConfig.mixture requires highFrac, highRange, lowRange.');
            hf = double(priorityConfig.highFrac);
            assert(isfinite(hf) && hf>=0 && hf<=1, 'highFrac must be in [0,1].');
            hr = priorityConfig.highRange; lr = priorityConfig.lowRange;
            assert(numel(hr)==2 && numel(lr)==2, 'highRange/lowRange must be [min,max].');
            assert(hr(2) >= hr(1) && lr(2) >= lr(1), 'priority ranges must have min<=max.');

            % Two-component mixture: "high" and "low" ranges with fraction highFrac.
            nHigh = round(hf * R);
            nLow  = R - nHigh;
            highP = hr(1) + (hr(2)-hr(1)) * rand(nHigh,1);
            lowP  = lr(1) + (lr(2)-lr(1)) * rand(nLow,1);
            rawP  = [highP; lowP];
            flags = [true(nHigh,1); false(nLow,1)];
            perm  = randperm(R);
            Rq.value  = rawP(perm);
            Rq.is_high = flags(perm);

            s = sum(Rq.value);
            if s == 0
                Rq.normalized_value = ones(R,1)/R;
            else
                Rq.normalized_value = Rq.value / s;
            end

        otherwise
            error('Unknown priorityConfig.method "%s"', priorityConfig.method);
    end

    % ---------- 2) Assign profiles (shuffled order) ----------
    profIdx = repelem([profileMix.pIdx], [profileMix.count]);
    profIdx = profIdx(randperm(R));
    Rq.profile_index = profIdx(:);

    % Also carry profile names for easier analysis/logging
    names = strings(P,1);
    for i = 1:P
        names(i) = string(getfield_default(req_profiles(i),'name',sprintf('profile_%d',i)));
    end
    Rq.profile_name = names(Rq.profile_index);

    % ---------- 3) Initialize outputs from org (fallbacks) ----------
    % Start every request at org thresholds, then overwrite only INSIDE scope.
    % (We used to carry per-request signs; those are removed—signs are global now.)
    Rq.lat_threshold = repmat(org.latency_threshold(:).',  R, 1);  % R×N
    Rq.acc_threshold = repmat(org.accuracy_threshold(:).', R, 1);  % R×N
    Rq.f1_threshold  = repmat(org.f1_threshold(:).',      R, 1);  % R×N

    % Scope bookkeeping (mask per request; explicit node lists for traceability)
    Rq.scope_mask      = false(R, N);
    Rq.scoped_nodes    = cell(R,1);

    % Record policy & per-request effective mode (for debugging and audits)
    Rq.scope_policy      = string(getfield_default(scopeConfig,'mode_policy','global'));
    if Rq.scope_policy == "global"
        Rq.scope_global_mode = string(getfield_default(scopeConfig,'global_mode','subtree'));
    else
        Rq.scope_global_mode = "";
    end
    Rq.scope_mode = strings(R,1);   % filled per request below

    % Anchor traces (cell per request; vectors for multi_subtree selections)
    Rq.anchor_type = cell(R,1);   % string array per r (e.g., ["CU","CU"])
    Rq.anchor_node = cell(R,1);   % double row vector per r
    Rq.anchor_nr   = cell(R,1);   % double row vector of near-RT ids per r

    % Keep full selector meta (optional; useful in audits)
    Rq.selector_meta = cell(R,1);

    % ---------- 4) Per-request: pick scope & draw thresholds ----------
    % levels: 1×N numeric levels in {1,2,3,4}; used to map per-level latency.
    levels = topo.level(:).';   % row vector to index by logical mask

    for r = 1:R
        p = req_profiles(profIdx(r));

        % (a) Select nodes for this request (policy in separate file). The
        %     selector is the sole source of truth for the effective mode —
        %     it always populates meta.effective_mode.
        [nodes_r, meta] = select_nodes_for_request(p, topo, H, scopeConfig, omega);
        Rq.scope_mode(r) = string(meta.effective_mode);

        % Record anchors if provided (empty for whole_topology etc.)
        if isstruct(meta)
            if isfield(meta,'anchor_type') && ~isempty(meta.anchor_type)
                Rq.anchor_type{r} = string(meta.anchor_type);
            else
                Rq.anchor_type{r} = strings(0,1);
            end
            if isfield(meta,'anchor_node') && ~isempty(meta.anchor_node)
                Rq.anchor_node{r} = meta.anchor_node(:).';
            else
                Rq.anchor_node{r} = zeros(1,0);
            end
            if isfield(meta,'anchor_nr') && ~isempty(meta.anchor_nr)
                Rq.anchor_nr{r} = meta.anchor_nr(:).';
            else
                Rq.anchor_nr{r} = zeros(1,0);
            end
            Rq.selector_meta{r} = meta;  % keep everything for debugging
        else
            Rq.selector_meta{r} = struct();
        end

        % -------- sanitize selector output (safety net) --------
        % - coerce to row vector
        % - drop NaN/Inf/out of bounds
        % - deduplicate while preserving order
        nodes_r = nodes_r(:).';
        nodes_r = nodes_r(isfinite(nodes_r) & nodes_r>=1 & nodes_r<=N);
        if ~isempty(nodes_r)
            nodes_r = unique(nodes_r, 'stable');
        end

        % Scope mask + explicit list
        mask = false(1,N);
        mask(nodes_r) = true;
        Rq.scope_mask(r,:) = mask;
        Rq.scoped_nodes{r} = nodes_r(:).';

        % (c) Draw thresholds from profile only INSIDE the scope.
        %     • latencyRanges is 4×2: rows correspond to levels 1..4.
        %     • acc/f1 ranges are scalar per request (applied to all in-scope nodes).
        if any(mask)
            % (already pre-validated outside the loop; assertions kept as documentation)
            assert(isfield(p,'latencyRanges') && isequal(size(p.latencyRanges),[4,2]), ...
                'req_profiles(%d).latencyRanges must be 4×2 [min,max] per level.', profIdx(r));
            assert(isfield(p,'accRange') && numel(p.accRange)==2, ...
                'req_profiles(%d).accRange must be [min,max].', profIdx(r));
            assert(isfield(p,'f1Range') && numel(p.f1Range)==2, ...
                'req_profiles(%d).f1Range must be [min,max].', profIdx(r));

            Lrng = p.latencyRanges;   % 4×2 [min,max] per level (order 1..4)

            % Sample a single latency value per level (vector of length 4).
            lat_by_level = Lrng(:,1) + (Lrng(:,2)-Lrng(:,1)) .* rand(4,1);

            % Sample scalar accuracy & F1 for the request (applied to all in-scope nodes).
            t_acc = p.accRange(1) + (p.accRange(2)-p.accRange(1)) * rand();
            t_f1  = p.f1Range(1)  + (p.f1Range(2)-p.f1Range(1))  * rand();

            % Write into the rows/cols corresponding to this request and scope.
            % NOTE: levels(mask) returns the level index (1..4) per in-scope node.
            Rq.lat_threshold(r,mask) = lat_by_level(levels(mask));
            Rq.acc_threshold(r,mask) = t_acc;
            Rq.f1_threshold(r,mask)  = t_f1;
        end
    end

    % Final dimensionality assertions (cheap safety nets):
    assert(isequal(size(Rq.lat_threshold), [R, N]), 'lat_threshold must be R×N.');
    assert(isequal(size(Rq.acc_threshold), [R, N]), 'acc_threshold must be R×N.');
    assert(isequal(size(Rq.f1_threshold),  [R, N]), 'f1_threshold must be R×N.');
    assert(isequal(size(Rq.scope_mask),    [R, N]), 'scope_mask must be R×N logical.');

end





% ============================== Helpers =============================== %

function out = getfield_default(s, f, def)
    % Safe getfield with default; treats missing or empty as default.
    if isstruct(s) && isfield(s, f) && ~isempty(s.(f))
        out = s.(f);
    else
        out = def;
    end
end

