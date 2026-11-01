function [kpi_need, notes] = make_kpi_config(mode, du_kpi_at_cu, registry, models, ad_scenario)
% MAKE_KPI_CONFIG
% ------------------------------------------------------------------------------
% Build the KPI-consumption mask (M × K logical) for the canonical 8-model
% catalog. Each model draws whole registry groups, not hand-picked KPI subsets,
% per the Option C tier-matching design: coverage of a node requires the
% subset of a model's diet whose origin tier matches that node's own tier.
%
% Inputs
%   mode           : "per_model" | "tier_uniform" — accepted but currently a
%                    no-op (see Changelog); kept for call-signature stability.
%   du_kpi_at_cu   : logical
%                    • true  → CU models (M3/M4) additionally draw the whole
%                      DU_E2 group (not a partial "bridge" — see Changelog)
%                    • false → CU models draw CU_E2 only
%   registry       : from build_kpi_registry() (must have .idx and .names)
%   models         : optional struct array with fields .name (string), .tier (1..4)
%                    If omitted, a canonical 8-model list is used.
%   ad_scenario    : "broad" | "ue_attack" — accepted but currently a no-op
%                    (see Changelog); kept for call-signature stability.
%
% Outputs
%   kpi_need       : (M × K) logical; kpi_need(m,k)=1 if model m consumes KPI k
%   notes          : struct(M×1) with fields:
%                      .name, .tier, .kpi_ids, .kpi_names, .rationale
%                    Not consumed anywhere downstream (checked) — informational only.
%
% Model → group mapping (fixed; not selectable per instance)
%   M1, M2         : DU_E2
%   M3, M4         : CU_E2 (+ DU_E2, whole group, when du_kpi_at_cu)
%   M5, M6         : DU_E2 + CU_E2 + RIC_NATIVE
%   M7, M8         : NONRT_NATIVE + CU_O1 + DU_O1
% ------------------------------------------------------------------------------

arguments
    mode (1,1) string {mustBeMember(mode,["per_model","tier_uniform"])}
    du_kpi_at_cu (1,1) logical
    registry struct
    models = []
    ad_scenario (1,1) string {mustBeMember(ad_scenario,["broad","ue_attack"])} = "broad"
end
% NOTE: mode and ad_scenario are validated above but not read below — see
% the 2026-09-11 changelog entry for why.

% --- sizes / basic checks ------------------------------------------------
assert(isfield(registry,'tot_kpis') && isfield(registry,'idx') && isfield(registry,'kpis'), ...
    'registry must have fields .tot_kpis, .idx, .kpis');

K = registry.tot_kpis;              % total KPIs from registry
if isempty(models)
    models = default_models();      % canonical 8
end
M = numel(models);
assert(M == 8, 'This configuration expects 8 models (M1..M8).');

% --- helpers -------------------------------------------------------------
idx     = registry.idx;
getIds  = @(g) get_ids_safe(idx, g);              % row vector or []
uniqcat = @(varargin) unique([varargin{:}], 'stable');

% --- group pools -----------------------------------------------------------
DU_E2        = getIds('DU_E2');
CU_E2        = getIds('CU_E2');
RIC_NATIVE   = getIds('RIC_NATIVE');
DU_O1        = getIds('DU_O1');
CU_O1        = getIds('CU_O1');
NONRT_NATIVE = getIds('NONRT_NATIVE');

% Every KPI belongs to exactly one group (build_kpi_registry's own post-check
% guarantees this), so the fallback pool is simply every id.
ANY_ALL = 1:K;

% ===================== Model → group mapping (Option C, fixed) ==========
Ssets = cell(1,8);
Ssets{1} = DU_E2;                                     % M1 DU
Ssets{2} = DU_E2;                                     % M2 DU
if du_kpi_at_cu
    Ssets{3} = uniqcat(CU_E2, DU_E2);                 % M3 CU (+DU, policy on)
    Ssets{4} = uniqcat(CU_E2, DU_E2);                 % M4 CU (+DU, policy on)
else
    Ssets{3} = CU_E2;                                 % M3 CU
    Ssets{4} = CU_E2;                                 % M4 CU
end
Ssets{5} = uniqcat(DU_E2, CU_E2, RIC_NATIVE);          % M5 Near-RT hub
Ssets{6} = uniqcat(DU_E2, CU_E2, RIC_NATIVE);          % M6 Near-RT hub
Ssets{7} = uniqcat(NONRT_NATIVE, CU_O1, DU_O1);        % M7 Non-RT hub
Ssets{8} = uniqcat(NONRT_NATIVE, CU_O1, DU_O1);        % M8 Non-RT hub

% ===================== Build outputs ====================================
kpi_need = false(M, K);
notes(M,1) = struct('name',"",'tier',NaN,'kpi_ids',[],'kpi_names',strings(0,1),'rationale',"");

for m = 1:M
    ids = unique(Ssets{m}, 'stable');
    ids = ids(ids>=1 & ids<=K);
    if isempty(ids), ids = ANY_ALL(1); end
    kpi_need(m, ids) = true;

    notes(m).name    = models(m).name;
    notes(m).tier    = models(m).tier;
    notes(m).kpi_ids = ids;
    if isfield(registry,'names') && ~isempty(registry.names)
        notes(m).kpi_names = registry.names(ids);
    else
        notes(m).kpi_names = "n/a";
    end

    switch m
        case {1,2}, notes(m).rationale = "DU-origin (DU_E2).";
        case {3,4}
            if du_kpi_at_cu
                notes(m).rationale = "CU-origin (CU_E2) + DU-origin (DU_E2, policy on).";
            else
                notes(m).rationale = "CU-origin (CU_E2); DU reach disabled by policy.";
            end
        case {5,6}, notes(m).rationale = "Near-RT hub: DU_E2 + CU_E2 + RIC_NATIVE.";
        case {7,8}, notes(m).rationale = "Non-RT hub: NONRT_NATIVE + CU_O1 + DU_O1.";
    end
end

end % make_kpi_config

% ---------- helpers ----------
function ids = get_ids_safe(s, g)
% Return row vector of ids or []
if isfield(s,g) && ~isempty(s.(g))
    v = s.(g);
    ids = reshape(v(:),1,[]);
else
    ids = [];
end
end

% ---------- canonical 8-model catalog ----------
function models = default_models()
names = [ ...
    "M1 DU-Radio-Lite",  "M2 DU-Radio-Deep", ...
    "M3 CU-QoS-Lite",    "M4 CU-Cross-Layer", ...
    "M5 nRT-Domain-Lite","M6 nRT-Ctrl/Mob", ...
    "M7 Non-RT-Baseline","M8 Non-RT-Audit" ...
    ];
tiers = [4,4,3,3,2,2,1,1];   % 1=Non-RT, 2=Near-RT, 3=CU, 4=DU
models = repmat(struct('name',"",'tier',NaN), numel(names), 1);
for i=1:numel(names)
    models(i).name = names(i);
    models(i).tier = tiers(i);
end
end
