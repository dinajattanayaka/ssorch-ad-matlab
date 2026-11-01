function registry = build_kpi_registry()
% BUILD_KPI_REGISTRY
% ------------------------------------------------------------------------------
% Authoritative KPI catalog used across the pipeline.
% Each KPI has: id, name, group, origin tier (src_level), and a descriptive
% 'interface' hint (routing is enforced elsewhere).
%
% Tiers (origins): 1 = Non-RT RIC (SMO), 2 = Near-RT RIC, 3 = CU, 4 = DU
%
% Groups (quick legend; groups ≠ transport interfaces):
%   DU_E2         DU-origin radio/MAC KPMs, delivered over E2
%   CU_E2         CU-origin RRC/NGAP KPMs, delivered over E2
%   RIC_NATIVE    Near-RT RIC platform-native KPMs (no E2/O1 hop; self-produced)
%   DU_O1         DU-origin PM aggregates and FM alarm counts, delivered over O1
%   CU_O1         CU-origin PM aggregates and FM alarm counts, delivered over O1
%   NONRT_NATIVE  Non-RT RIC (SMO) platform-native KPMs (self-produced)
%
% IMPORTANT:
%   • src_level is where the KPI is PRODUCED. Transport/interface constraints
%     (E2/O1) are enforced by kpi_ifc_mask and path/policy later.
%   • The 'interface' string distinguishes E2 / O1-PM / O1-FM / native, but
%     routing enforcement itself is not implemented in this file.
%   • Catalog is scoped to one anomaly scenario: RRC-layer signaling storm
%     (mass connection-attempt / re-establishment churn). Every KPI here was
%     chosen because it plausibly moves under that specific attack, not
%     because it's generically DU/CU/RIC-relevant.
% ------------------------------------------------------------------------------

    registry = struct();

    % -------------------- Default origin per group (overridable per-KPI) ----
    srcLevel.DU_E2        = 4;  % DU
    srcLevel.CU_E2        = 3;  % CU
    srcLevel.RIC_NATIVE   = 2;  % Near-RT RIC
    srcLevel.DU_O1        = 4;  % DU (via O1)
    srcLevel.CU_O1        = 3;  % CU (via O1)
    srcLevel.NONRT_NATIVE = 1;  % Non-RT RIC (SMO)

    % -------------------- Group index buckets (filled below) ----------------
    idx = struct('DU_E2',[],'CU_E2',[],'RIC_NATIVE',[], ...
                 'DU_O1',[],'CU_O1',[],'NONRT_NATIVE',[]);

    % -------------------- Define KPIs (dynamic list; no hard-coded K) -------
    k = struct('id',{},'name',{},'group',{},'src_level',{},'interface',{},'notes',{});

    % --- DU / E2 (signaling-storm radio/MAC footprint) ---
    k(end+1) = makeK( "RACH_preamble_rate",      "DU_E2", srcLevel.DU_E2, "E2", ...
                      "RACH preambles received per second; onset of a connection flood.");
    k(end+1) = makeK( "Msg3_fail_ratio",         "DU_E2", srcLevel.DU_E2, "E2", ...
                      "Failed over all Msg3 CRCs; early failed attempts.");
    k(end+1) = makeK( "RACH_preamble_dist",      "DU_E2", srcLevel.DU_E2, "E2", ...
                      "Preambles per successful access, as reported by the UEs; RACH contention.");
    k(end+1) = makeK( "PDCCH_alloc_fail_count",  "DU_E2", srcLevel.DU_E2, "E2", ...
                      "Failed PDCCH allocations in the period; control-channel congestion.");

    % --- CU / E2 (signaling-storm RRC/NGAP footprint) ---
    k(end+1) = makeK( "RRC_conn_estab_att",   "CU_E2", srcLevel.CU_E2, "E2", ...
                      "RRC connection establishment attempts.");
    k(end+1) = makeK( "RRC_conn_estab_succ",  "CU_E2", srcLevel.CU_E2, "E2", ...
                      "RRC establishment successes; paired with att for failure rate.");
    k(end+1) = makeK( "UE_NG_conn_estab_att",   "CU_E2", srcLevel.CU_E2, "E2", ...
                      "UE-associated NG-connection establishment attempts, CU to AMF.");
    k(end+1) = makeK( "UE_NG_conn_estab_succ",  "CU_E2", srcLevel.CU_E2, "E2", ...
                      "UE-associated NG-connection establishment successes, CU to AMF.");

    % --- Near-RT RIC native (RIC-side E2 load and state, not repackaged DU/CU data) ---
    k(end+1) = makeK( "NearRT_indication_rate",   "RIC_NATIVE", srcLevel.RIC_NATIVE, "native", ...
                      "E2 indications received at the Near-RT RIC per second.");
    k(end+1) = makeK( "NearRT_tracked_UE_count",  "RIC_NATIVE", srcLevel.RIC_NATIVE, "native", ...
                      "UEs the Near-RT RIC tracks through per-UE E2 reports.");

    % --- DU / O1 (PM aggregates and FM alarm counts, distinct from DU_E2) ---
    k(end+1) = makeK( "RACH_preamble_rate_agg",    "DU_O1", srcLevel.DU_O1, "O1/PM", ...
                      "RACH preamble rate aggregated over the granularity period.");
    k(end+1) = makeK( "Cell_overload_alarm_count", "DU_O1", srcLevel.DU_O1, "O1/FM", ...
                      "Cell/DU overload alarms in the period.");

    % --- CU / O1 (PM aggregates and FM alarm counts, distinct from CU_E2) ---
    k(end+1) = makeK( "RRC_conn_estab_fail_ratio_agg", "CU_O1", srcLevel.CU_O1, "O1/PM", ...
                      "RRC establishment failure ratio aggregated over the granularity period.");
    k(end+1) = makeK( "RRC_congestion_alarm_count",    "CU_O1", srcLevel.CU_O1, "O1/FM", ...
                      "CU-CP signaling-congestion alarms in the period.");

    % --- Non-RT RIC native (SMO-side alarm load and state, not routed) ---
    k(end+1) = makeK( "NonRT_alarm_notification_rate", "NONRT_NATIVE", srcLevel.NONRT_NATIVE, "native", ...
                      "Alarm notifications received at the Non-RT RIC (SMO) per second.");
    k(end+1) = makeK( "NonRT_active_alarm_count",      "NONRT_NATIVE", srcLevel.NONRT_NATIVE, "native", ...
                      "Alarms not yet cleared in the Non-RT RIC (SMO) alarm list.");

    % -------------------- Assign numeric IDs and build group indices --------
    % Give sequential ids in the order we appended above.
    for i = 1:numel(k)
        k(i).id = i;
        g = char(k(i).group);
        assert(isfield(idx, g), 'build_kpi_registry:UnknownGroup', ...
            'KPI "%s" references unknown group "%s" (not one of the declared groups).', k(i).name, g);
        idx.(g)(end+1) = k(i).id;
    end

    % -------------------- Package registry ----------------------------------
    registry.kpis     = k;
    registry.idx      = idx;
    registry.groups   = srcLevel;                               % default origins by group
    registry.names    = string(arrayfun(@(x)x.name, k, 'UniformOutput', true));
    registry.tot_kpis = numel(k);                               % dynamic K

    % (Optional) helpful meta for debugging/UI (not used by pipeline)
    registry.meta.groups_present = sort(fieldnames(idx));




    % --- Post-check: group indices must cover exactly 1:tot_kpis (no gaps/dups)
    allBuckets = struct2cell(idx);         % 1×G cell, each is a vector of KPI ids
    allIds     = [allBuckets{:}];          % concat
    allIds     = allIds(:).';              % force row vector

    want = 1:registry.tot_kpis;
    ok   = isequal(sort(allIds), want);

    if ~ok
        % Diagnose: missing, extra (out-of-range), and duplicate ids
        missing = setdiff(want, allIds);   % ids not present in any group
        extras  = setdiff(allIds, want);   % ids that shouldn't be present

        % Duplicates (ids appearing in more than one bucket)
        [u,~,ic] = unique(allIds);
        dupVals  = u(accumarray(ic,1) > 1);

        error('build_kpi_registry:GroupIndexMismatch', ...
            ['Group index sets inconsistent.\n' ...
             '  tot_kpis: %d\n' ...
             '  Missing: %s\n' ...
             '  Extras:  %s\n' ...
             '  Duplicates: %s\n'], ...
             registry.tot_kpis, mat2str(missing), mat2str(extras), mat2str(dupVals));
    end
end % build_kpi_registry


% ---- local helper -------------------------------------------------------
function s = makeK(name, group, src_level, iface, notes)
    if nargin < 5, notes = ""; end
    s = struct('id',NaN, ...
               'name',string(name), ...
               'group',string(group), ...
               'src_level',src_level, ...
               'interface',string(iface), ...
               'notes',string(notes));
end
