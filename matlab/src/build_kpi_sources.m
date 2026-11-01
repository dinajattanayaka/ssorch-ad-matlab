function omega = build_kpi_sources(topo, registry, D, varargin)
% BUILD_KPI_SOURCES
% ------------------------------------------------------------------------------
% Construct the KPI *origin* matrix omega (K × D), where omega(k,d)=1 iff KPI k
% is PRODUCED at source d. Sources are mapped to concrete topology nodes.
%
% Levels (topo.level / registry.kpis(:).src_level):
%   1 = Non-RT RIC (SMO)   2 = Near-RT RIC   3 = CU   4 = DU
%
% Input (positional)
%   topo     : struct with fields:
%                .N      (scalar)   total nodes
%                .level  (1×N int)  node tier ∈ {1,2,3,4}
%   registry : from build_kpi_registry(); must expose:
%                .tot_kpis, .kpis(:).src_level, .kpis(:).group
%   D        : number of *sources* (may be ≤, =, or ≥ N; see source_nodes)
%
% Name–Value (optional; NV pairs or a single struct):
%   'source_nodes'          (1×D int)  mapping source d → node id ∈ [1..N].
%                                     If omitted and D==N → identity(1:N).
%                                     If omitted and D~=N → error (ambiguous).
%   'origin_overrides'      struct with optional fields:
%                           • by_kpi  : [K_override × 2] numeric matrix
%                                       [kpi_id, src_level] rows
%                                       (src_level ∈ {1,2,3,4})
%                           • by_group: struct with fields matching a
%                                       registry group name (e.g. DU_E2,
%                                       CU_E2, ...), each value = src_level
%                                       ∈ {1,2,3,4}
%                           Overrides apply before origin selection.
%   'warn_if_unplaced'      logical (default true)
%                           Warn if some KPIs have no eligible sources at
%                           their (possibly overridden) src level(s).
%
% Output
%   omega : K×D double ∈ {0,1}
%
% Design principles
%   • The *registry* is the single source of truth for KPI origin (src_level).
%   • Consumption (kpi_need) and reach/latency constraints are enforced
%     elsewhere; this function does *not* look at policies or paths.
% ------------------------------------------------------------------------------

% ---- basic checks on positional args ----
assert(isstruct(topo) && isfield(topo,'N') && isfield(topo,'level'), ...
    'topo must have fields .N and .level');
assert(isstruct(registry) && isfield(registry,'tot_kpis') && isfield(registry,'kpis'), ...
    'registry must have fields .tot_kpis and .kpis');
validateattributes(D, {'double'},{'scalar','integer','positive'});

K = registry.tot_kpis;
N = topo.N;

% ---- parse NV args (accept single struct or NV pairs) ----
NV.source_nodes          = [];
NV.origin_overrides      = struct();
NV.warn_if_unplaced      = true;

if ~isempty(varargin) && isscalar(varargin) && isstruct(varargin{1})
    s = varargin{1};
    f = fieldnames(s); v = struct2cell(s);
    varargin = reshape([f.'; v.'], 1, []);  % to NV list
end

ip = inputParser; ip.CaseSensitive = false; ip.KeepUnmatched = false;
addParameter(ip,'source_nodes',NV.source_nodes, ...
    @(x) isempty(x) || (isnumeric(x) && isvector(x) && all(mod(x,1)==0)));
addParameter(ip,'origin_overrides',NV.origin_overrides, ...
    @(s) isempty(s) || isstruct(s));
addParameter(ip,'warn_if_unplaced',NV.warn_if_unplaced, ...
    @(b) islogical(b) && isscalar(b));
parse(ip, varargin{:});
NV = ip.Results;

% ---- source→node mapping ----
src_nodes = NV.source_nodes;
if isempty(src_nodes)
    if D == N
        src_nodes = 1:N;
    else
        error(['build_kpi_sources:MissingMapping: When D ~= N, provide ''source_nodes'' ', ...
               '(1×D) mapping each source to a node id in [1..N].']);
    end
else
    src_nodes = src_nodes(:)';                         % row shape
    assert(numel(src_nodes)==D, 'source_nodes must have length D.');
    assert(all(src_nodes>=1 & src_nodes<=N), 'source_nodes must be within [1..N].');
end

% derive per-source tier
src_levels = topo.level(src_nodes);                    % 1×D (1..4)

% indices of sources by tier
src_nonrt = find(src_levels == 1);
src_nrt   = find(src_levels == 2);
src_cu    = find(src_levels == 3);
src_du    = find(src_levels == 4);

% normalize overrides
ov = NV.origin_overrides;
by_kpi   = [];
by_group = struct();
if ~isempty(ov)
    if isfield(ov,'by_kpi') && ~isempty(ov.by_kpi)
        by_kpi = ov.by_kpi;
        validateattributes(by_kpi, {'numeric'},{'ncols',2});
        assert(all(ismember(by_kpi(:,2),1:4)), 'override by_kpi src_level must be 1..4');
    end
    if isfield(ov,'by_group') && ~isempty(ov.by_group)
        by_group = ov.by_group;  % free-form struct with fields matching a registry group name
        gf = fieldnames(by_group);
        for gi = 1:numel(gf)
            v = by_group.(gf{gi});
            assert(isscalar(v) && isnumeric(v) && any(v==1:4), ...
                'override by_group.%s src_level must be scalar numeric in 1..4', gf{gi});
        end
    end
end

% helper: map tier→source indices
tier2src = @(lvl) switchcase(lvl, ...
    1, src_nonrt, ...
    2, src_nrt,   ...
    3, src_cu,    ...
    4, src_du,    ...
    [] );

% ---- allocate omega (K × D) ----
omega = zeros(K, D);

% ---- main loop: per-KPI origin selection ----
% We rely on registry.kpis(k).src_level unless overridden by by_kpi/by_group.
all_kpis = registry.kpis;
unplaced = false(K,1);

for k = 1:K
    % 1) start from registry
    lvl = try_get_src_level(all_kpis, k);
    
    % 2) apply overrides (specific KPI takes precedence over group-wide)
    if ~isempty(by_kpi)
        row = by_kpi(by_kpi(:,1)==k, :);
        if ~isempty(row)
            lvl = row(end,2); % if multiple entries, take the last
        end
    end
    if ~isempty(by_group)
        g = '';
        if isfield(all_kpis,'group') && ~isempty(all_kpis(k).group)
            g = char(all_kpis(k).group);
        end
        if ~isempty(g) && isfield(by_group, g) && ~isempty(by_group.(g))
            lvl = by_group.(g);
        end
    end
    
    % 3) resolve source indices from the (possibly overridden) tier
    src_idx = tier2src(lvl);

    if isempty(src_idx)
        unplaced(k) = true;
    else
        omega(k, src_idx) = 1;
    end
end

% finalize to {0,1}
omega = double(omega > 0);

% warn if requested
if NV.warn_if_unplaced && any(unplaced)
    k_missing = find(unplaced);
    names = "(names unavailable)";
    try
        nm = arrayfun(@(x) string(x.name), all_kpis(k_missing), 'UniformOutput', true);
        names = strjoin(nm, ", ");
    catch, end
    warning('build_kpi_sources:NoSourcesForSomeKPIs: %d KPI(s) had no eligible sources at their origin tier(s): [%s].', ...
        numel(k_missing), names);
end

% --- local helpers ----------------------------------------------------------
function out = switchcase(val, varargin)
% switchcase(v, k1,v1, k2,v2, ..., default)
% small utility to avoid long if/elseif ladders
    out = [];
    L = numel(varargin);
    i = 1;
    while i <= L-1
        if isequal(val, varargin{i})
            out = varargin{i+1}; return;
        end
        i = i + 2;
    end
    if i == L
        out = varargin{L}; % default
    end
end

function lvl = try_get_src_level(klist, idxK)
    % defensive getter with a clear error if absent
    if ~isfield(klist, 'src_level') || isempty(klist(idxK).src_level)
        error('Registry.kpis(%d) lacks src_level. Please set it in build_kpi_registry.', idxK);
    end
    lvl = klist(idxK).src_level;
    assert(isscalar(lvl) && any(lvl==1:4), 'src_level must be scalar ∈ {1..4}.');
end

end
