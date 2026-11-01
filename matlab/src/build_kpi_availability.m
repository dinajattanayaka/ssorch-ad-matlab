function [kpi_avail, omega_avail] = build_kpi_availability(topo, registry, omega, du_kpi_at_cu, varargin)
% BUILD_KPI_AVAILABILITY
% ------------------------------------------------------------------------------
% Construct host-side KPI availability masks (policy-level only).
%
% Outputs
%   kpi_avail   : K × N  boolean, host-level policy: may host n consume KPI k?
%   omega_avail : D × N  boolean, source→host policy: may source d send ANY
%                  allowed KPI to host n? (computed from omega & kpi_avail)
%
% Inputs
%   topo         : struct with fields
%                    .N     (number of nodes)
%                    .level (1=Non-RT, 2=Near-RT, 3=CU, 4=DU), 1×N
%   registry     : from build_kpi_registry() (uses .tot_kpis and .idx groups)
%   omega        : K × D producer map (1 if KPI k is produced at source d)
%   du_kpi_at_cu : logical policy
%                    • true  → CU hosts MAY consume DU-origin E2 KPIs (DU_E2)
%                    • false → CU hosts may NOT consume DU-origin E2 KPIs
%   varargin{1}  : (optional) 1×D int array `source_nodes` mapping each source
%                  index d to a topology node id in [1..N]. Validated if given,
%                  but not currently consumed by any computation below (see
%                  2026-09-11 changelog) — kept only so the call signature is
%                  ready if a future feature needs the explicit d→n mapping.
%
% Scope / Philosophy (very important)
%   • This function is *policy-only gating*. It does NOT enforce interface usage,
%     path existence, or latency budgets. Those are handled downstream by your:
%       - interface/path reachability (sigma-based),
%       - detect policy (edge_tight / nrt_band / nonrt_band),
%       - “has_input” strictness and coverage gating.
%   • By default we allow all KPI groups at all host tiers EXCEPT the DU→CU
%     radio set when du_kpi_at_cu = false. That keeps O1 and Near-RT-native
%     flows possible if your paths/policies permit them.
%
% Group awareness
%   • DU-origin E2 KPIs: group DU_E2 (the only group this file's policy gate
%     touches; optional/no-op if absent from registry.idx)
%   • Other groups (CU_E2, RIC_NATIVE, DU_O1, CU_O1, NONRT_NATIVE) are not
%     gated here — interface and latency rules decide their feasibility.
% ------------------------------------------------------------------------------

    % Optional mapping: source index d → node id n_d
    if nargin < 5 || isempty(varargin{1})
        source_nodes = [];
    else
        source_nodes = varargin{1};
        validateattributes(source_nodes, {'numeric'},{'row','integer','positive'});
    end

    % ---- shapes ----
    K = registry.tot_kpis;
    N = topo.N;

    assert(size(omega,1) == K, 'omega must have K=%d rows (one per KPI).', K);


    % ---- start permissive (all KPIs allowed everywhere) ----
    kpi_avail = true(K, N);


    % ---- tier masks ----
    lvl  = topo.level(:).';
    isCU = (lvl == 3);
    

    % ---- DU-origin E2 KPI id set (blocked at CU hosts when sharing is off) ----
    ids_du_e2 = [];
    if isfield(registry,'idx') && isfield(registry.idx,'DU_E2')
        ids_du_e2 = registry.idx.DU_E2(:)';
    end

    % ---- policy: when sharing OFF, forbid DU-origin KPIs at CU hosts ----
    if ~du_kpi_at_cu && any(isCU) && ~isempty(ids_du_e2)
        kpi_avail(ids_du_e2, isCU) = false;
    end


    % NOTE: We do NOT gate CU_E2, RIC_NATIVE, DU_O1, CU_O1, or NONRT_NATIVE
    %       here. That allows O1/RIC-native flows to appear when paths+latency permit.

    % ---- derive source→host availability from KPI→source + KPI→host ----
    % omega:     K × D (producer map)
    % kpi_avail: K × N (host policy)
    % Result:    D × N (any overlap implies d may send something to n) —
    % already total over every (d,n) pair, self-pairs included; no separate
    % self-consumption step is needed (see 2026-09-11 changelog).
    omega_bin   = logical(omega);
    omega_avail = (omega_bin.' * kpi_avail) > 0;   % D × N logical

    % Ensure boolean outputs
    kpi_avail   = logical(kpi_avail);
    omega_avail = logical(omega_avail);
end
