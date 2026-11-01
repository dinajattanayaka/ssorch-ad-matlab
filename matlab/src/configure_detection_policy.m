function DP = configure_detection_policy(policy)
% CONFIGURE_DETECTION_POLICY
% ------------------------------------------------------------------------------
% Purpose
%   Build a detection-policy configuration for the 8-model catalog:
%     - Intrinsic detection latencies per (tier × model)
%     - Fallback thresholds (per level)
%     - Request profiles (FastFlag / ContextAware / DeepAnalytics)
%     - Coverage flags (whether Near-RT / Non-RT may cover CU/DU by latency)
%     - Allowed deployment levels per model (for place_ok)
%     - Tight Big-M for latency constraints
%
%   This function is intentionally *narrow*: it does NOT change CPU caps,
%   bandwidth caps, model accuracies/F1, KPI sets, or data rates. Keep those
%   orthogonal so A/B results remain apples-to-apples.
%
% Usage (typical):
%   DP = configure_detection_policy('edge_tight');   % or 'nrt_band', 'nonrt_band'
%
%   % 1) Inject per-level/per-model intrinsic latencies (K=4 levels, M=8 models)
%   latency_range = DP.latency_range;    % 4×8
%   %    Then build node×model 'latency_values' as you already do:
%   %    for lvl=1:K
%   %        nodes = find(topo.level == lvl);
%   %        for m=1:M, latency_values(m, nodes) = latency_range(lvl, m); end
%   %    end
%
%   % 2) Use fallback thresholds & request profiles directly
%   fallback_profile = DP.fallback_profile;
%   req_profiles     = DP.req_profiles;
%
%   % 3) Enforce placements: build place_ok from DP.allowed_levels <-------- we are not using this
%   %    place_ok(m,n) = ismember(topo.level(n), DP.allowed_levels{m});
%   %    and add X_bin(m,n) <= place_ok(m,n) to the MILP.
%
%   % 4) Prefer using DP.max_latency for your Big-M to avoid accidental inflation
%   big_M_latency = DP.max_latency;
%
% Inputs
%   policy ∈ {'edge_tight','nrt_band','nonrt_band'}
%
% Outputs (struct DP)
%   .latency_range         (4×8 double) intrinsic model latency by level (ms)
%   .fallback_profile      (struct)  .latencyRanges [4×1], .accRange, .f1Range
%   .req_profiles          (1×3 struct) with .name, .latencyRanges [4×2],
%                          .accRange, .f1Range
%   .flags                 (struct)  .allow_nrt_cover_cu_du, .allow_nonrt_cover_cu_du
%   .allowed_levels        (1×8 cell) allowed tiers per model (for place_ok)
%   .model_names           (1×8 string) labels for audit logs
%   .max_latency          (scalar) max intrinsic latency over *allowed* cells
%
% Design notes
%   - Intrinsic latency depends on two things, in order of importance:
%     (1) diet size -- how many distinct KPI sources (DU_E2/CU_E2 = 4 KPIs
%     each, RIC_NATIVE/DU_O1/CU_O1 = 2 each, see make_kpi_config.m) a model
%     must gather and time-align before it can even start scoring. This is
%     the primary driver *within* a host tier: models sharing a host but
%     drawing from more origin tiers/interfaces are slower, e.g. M5/M6
%     (3-group diet) are the slowest models hosted at Near-RT, not the
%     fastest. (2) CPU cost, secondary -- differentiates models that share
%     the same diet size (every native pair, e.g. M1/M2, has identical diet
%     size, so CPU cost alone explains why the "Deep/Cross/Ctrl/Audit"
%     sibling is always slower than its "Lite/Baseline" pair).
%     Cross-tier scale (DU/CU low tens of ms, Near-RT ~110-250ms, Non-RT
%     ~1.8-3.6s) follows O-RAN's tiered control-loop budgets (Near-RT:
%     10ms-1s), not compute power -- Non-RT hosts have the *most* CPU
%     capacity of any tier yet the slowest latency, since latency here
%     reflects network-wide aggregation scope, not processing speed.
%   - Disallowed (level,model) pairs are hand-filled with a benign value
%     equal to the *row's* maximum eligible latency (not NaN): solve_milp.m's
%     "selected_latency equality" constraint block indexes every (model,host)
%     pair unconditionally, regardless of Table-4 eligibility, so a NaN here
%     would land directly in a solver-facing constraint row. These cells are
%     never actually selectable regardless of their value -- has_input's
%     full-diet-reachability condition already blocks them structurally
%     (e.g. no interface routes M7's NONRT_NATIVE component to a DU host) --
%     the benign fill only exists so the unused cell can't inject an invalid
%     number into the solver. (`place_ok`/DP.allowed_levels do NOT enforce
%     this -- see the "we are not using this" note above; has_input does.)
% ------------------------------------------------------------------------------

arguments
    policy (1,1) string {mustBeMember(policy,["edge_tight","nrt_band","nonrt_band"])}
end

% -------------------- 0) Fixed catalog meta (8 models) -------------------------
DP.model_names = [ ...
    "M1 DU-Radio-Lite",  "M2 DU-Radio-Deep", ...
    "M3 CU-QoS-Lite",    "M4 CU-Cross-Layer", ...
    "M5 nRT-Domain-Lite","M6 nRT-Ctrl/Mob", ...
    "M7 Non-RT-Baseline","M8 Non-RT-Audit" ...
    ];

% Allowed tiers per model (levels: 1=Non-RT, 2=Near-RT, 3=CU, 4=DU),
% matching the published Table 4 "Hosting tiers" column exactly.
DP.allowed_levels = { ...
    [2,3,4], ... % M1 DU-Lite:   DU, CU, Near-RT RIC
    [2,3,4], ... % M2 DU-Deep:   DU, CU, Near-RT RIC
    [2,3],   ... % M3 CU-Lite:   CU, Near-RT RIC
    [2,3],   ... % M4 CU-Cross:  CU, Near-RT RIC
    [2],     ... % M5 nRT-Lite:  Near-RT RIC
    [2],     ... % M6 nRT-Ctrl/Mob: Near-RT RIC
    [1],     ... % M7 Non-RT-Baseline: Non-RT RIC
    [1]      ... % M8 Non-RT-Audit:    Non-RT RIC
    };

% -------------------- 1) Intrinsic capability (ms) -----------------------------
% Rows correspond to host tier: [Non-RT; Near-RT; CU; DU]
% Columns are models M1..M8 (hosted-at-tier detection/processing horizon in ms)
% Table-4-ineligible cells (see DP.allowed_levels above) are hand-filled to
% each row's own eligible max -- see the "Design notes" section above for why.

DP.latency_range = [
    3600   3600   3600   3600   3600   3600   1800   3600 ;  % Non-RT tier  (M7/M8 eligible; rest filled to row max)
     110    140    170    200    230    260    260    260 ;  % Near-RT tier (M1-M6 eligible; M7/M8 filled to row max)
       2      4      6      8      8      8      8      8 ;  % CU tier     (M1-M4 eligible; M5-M8 filled to row max)
       1      3      3      3      3      3      3      3    % DU tier     (M1/M2 eligible; M3-M8 filled to row max)
];



% Maximum latency only over *allowed* entries
allowed_mask = false(size(DP.latency_range));
for m=1:numel(DP.allowed_levels)
    allowed_mask(DP.allowed_levels{m}, m) = true;
end
DP.max_latency = max(DP.latency_range(allowed_mask), [], 'all');

% -------------------- 2) Fallback thresholds & flags by policy -----------------
switch policy
    % ============================ EDGE-TIGHT ============================
    case "edge_tight"
        DP.fallback_profile = struct( ...
            'name',"Fallback-EdgeTight", ...
            'latencyRanges',[9000; 600; 10; 10], ...   % strictly ≥ profile caps -- CU/DU deliberately
            'accRange',0.65, ...                       % kept inside the ~10ms O-RAN DU-tier real-time
            'f1Range',0.55);                            % envelope (Det-RAN). Lowered from 0.75/0.60 --
                                                         % already inert against the current catalog floor
                                                         % (M1=0.80/0.75 clears either with margin), pure
                                                         % headroom unlock for the three profiles' own
                                                         % ranges below, not a floor that ever binds itself.

        DP.flags = struct('allow_nrt_cover_cu_du',true, 'allow_nonrt_cover_cu_du',true);

        % rows per profile: [Non-RT; nRT; CU; DU]
        % Non-RT rows kept constant across all 3 policies.
        % nRT row: sized for M5/M6's Near-RT latencies (230/260ms, see
        % DP.latency_range above) -- edge_tight/nrt_band always share this
        % row, and this is also what guarantees Near-RT's own self-coverage
        % (nothing else ever covers a Near-RT node). FF touches M5's own
        % value at its low edge (Always); M6 stays excluded from FF/CA on
        % latency alone since accuracy doesn't exclude it here (no
        % "Lite"-sibling accuracy gate at Near-RT), same differentiating
        % role latency already plays for native pairs elsewhere.
        % CU/DU rows: kept inside the ~10ms real-time budget (DU/CU's
        % control-loop window, Det-RAN) -- widened just enough to give every
        % profile a real (not knife-edge) DU/CU admission rate once the
        % model catalog's own accuracy/F1 span moved: DU floor anchors to
        % M2's own DU-self latency (3ms), CU floor to M4's own CU-hosted
        % latency (8ms is the row max, so CU's ceiling reuses it directly);
        % DeepAnalytics' band is pushed to the top of both tiers (9-10ms)
        % only to stay ordered above ContextAware, tying the DU fallback at
        % its own upper edge -- the same "tie at the fallback, not below
        % it" pattern already used at the CU/DU boundary elsewhere in this
        % file.
        DP.req_profiles = def_req_profiles( ...
            [3600 3900;   230  400;   6   9  ;   3 9  ], ...  % FastFlag
            [4000 4500;   245  450;   7.5 9.5;   5 9.5], ...  % ContextAware
            [4500 5000;   260  500;   9.5 10 ;   9 10 ] ...   % DeepAnalytics
        );

    % ============================ NRT-BAND ==============================
    case "nrt_band"
        DP.fallback_profile = struct( ...
            'name',"Fallback-NearRTBand", ...
            'latencyRanges',[9000; 600; 500; 400], ...
            'accRange',0.65, ...
            'f1Range',0.55);

        DP.flags = struct('allow_nrt_cover_cu_du',true, 'allow_nonrt_cover_cu_du',true);

        % rows per profile: [Non-RT; nRT; CU; DU]
        % nRT row shares edge_tight's fix -- see its comment above.
        % CU/DU rows: every low edge anchors to a real model's own latency
        % (the same convention LAT_LOW_GUARD uses) so the Near-RT hub
        % models (M5/M6) can genuinely reach CU/DU under this policy, not
        % just Near-RT itself -- the whole reason this policy is distinct
        % from edge_tight. FastFlag's low edges are M2 (fastest
        % FastFlag-eligible DU-covering model) and M4 (fastest
        % FastFlag-eligible CU-covering model), both real Always
        % admissions. ContextAware's low edges are M3 (DU, composes with
        % its own accuracy gate rather than double-gating it) and M5 (CU,
        % unconditionally accuracy-eligible at Near-RT, so also a real
        % Always). DeepAnalytics' CU low edge clears every Near-RT-hosted
        % model Always; its DU low edge keeps a graduated, cost-ordered
        % tail across M4/M5/M6 instead of a hard wall, so Near-RT-sourced
        % DU coverage stays a real, weight-dependent orchestrator choice.
        DP.req_profiles = def_req_profiles( ...
            [3600 3900;   230 400;   230 350;   230 290], ...  % FastFlag
            [4000 4500;   245 450;   240 395;   240 305], ...  % ContextAware
            [4500 5000;   260 500;   260 450;   260 315] ...   % DeepAnalytics
            );


    % =========================== NONRT-BAND =============================
    case "nonrt_band"
        DP.fallback_profile = struct( ...
            'name',"Fallback-NonRTBand", ...
            'latencyRanges',[9000; 7000; 6000; 6000], ... % ≥ DA maxima per tier
            'accRange',0.65, ...
            'f1Range',0.55);

        DP.flags = struct('allow_nrt_cover_cu_du',true, 'allow_nonrt_cover_cu_du',true);

        % rows: [NonRT;       nRT;         CU;          DU]
        % Non-RT rows fixed to match edge_tight / nrt_band. Near-RT/CU/DU
        % collapsed to one tied range per profile: every model here already
        % clears latency at 100% once Near-RT/CU/DU are given this much
        % room, so a real, wide margin costs nothing and there is no
        % remaining calibration target to differentiate columns for --
        % admission at this policy is decided entirely by accuracy/F1.
        DP.req_profiles = def_req_profiles( ...
            [3600 3900;   3600 3900;   3600 3900;   3600 3900], ...  % FF
            [4000 4500;   4000 4500;   4000 4500;   4000 4500], ...  % CA
            [4500 5000;   4500 5000;   4500 5000;   4500 5000] ...   % DA
            );

end


end % configure_detection_policy


% ====================== helpers (local to this file) ===========================

function RP = def_req_profiles(ff_range, ca_range, da_range)
% DEF_REQ_PROFILES (guarded, policy-independent Acc/F1)
% -------------------------------------------------------------------------
% Goal:
%   1) Guarantee at least one *native* model is feasible per tier, per
%      profile -- EXCEPT Non-RT under FastFlag, which stays a deliberate
%      gap, though the reason changed: FastFlag's scope config never
%      actually includes a Non-RT node in the first place
%      (include_nonrt=false in make_scope_config.m), so this row exists in
%      every profile's threshold struct without FastFlag ever exercising
%      it. Were it reachable, latency alone would no longer foreclose it
%      the way it used to -- both M7 (1800ms) and M8 (3600ms) clear
%      FastFlag's current Non-RT band (3600-3900ms) on that axis alone --
%      so it would then come down to accuracy/F1 (M7~20%, M8~48% joint
%      pass rate against the current catalog), not a hard latency wall.
%   2) Reduce Acc/F1 overlap among FF/CA/DA to make the profiles distinct
%      while keeping feasibility across random draws.
%   3) Keep Acc/F1 independent from policy blocks; only latency bands vary
%      by policy (edge_tight / nrt_band / nonrt_band) upstream.
%
% FastFlag/ContextAware/DeepAnalytics accuracy+F1 ranges are solved (not
% hand-picked) against the current 8-model catalog to hit explicit
% per-model admission targets, widest-to-narrowest in that order -- see
% each profile's own comment below for its specific reasoning and pass
% rates. See accuracy_values/f1_score_values in algo_rand_topo_w_dist.m
% for the catalog values this depends on.
%
% Latency guard (strict low edges) mapped to each tier's fastest eligible
% model (not necessarily its "native" one):
%   Non-RT: M7 → 1800 (still the tier's fastest)
%   nRT   : M1 → 110 (fastest Near-RT-hosted model)
%   CU    : M3 → 6
%   DU    : M2 → 2 (M2's own DU latency is now 3ms; every current ff/ca/da
%           low edge already sits at or above 3, so this guard's exact
%           value doesn't change any outcome either way -- left as-is)
% NOTE: With our current ff/ca/da ranges we already respect these minima,
%       so this guard is inert today but protects future edits.
% -------------------------------------------------------------------------

    % ---------- 1) Apply tier low-edge guards (strict side) ----------
    % rows: [NonRT; nRT; CU; DU]
    LAT_LOW_GUARD = [1800; 110; 6; 2];

    ff_range(:,1) = max(ff_range(:,1), LAT_LOW_GUARD);
    ca_range(:,1) = max(ca_range(:,1), LAT_LOW_GUARD);
    da_range(:,1) = max(da_range(:,1), LAT_LOW_GUARD);

    % ---------- 2) Define profiles (Acc/F1 caps fixed across policies) ----------
    % Conventions:
    %   • "caps" mean request requires Acc ≥ accRange(1) & ≤ accRange(2),
    %     same for F1. If you treat upper bound as inclusive, you can subtract
    %     a tiny eps from CA/DA uppers to avoid boundary ties.

    % ---------------- FastFlag (tight) ----------------
    % FF scopes ALL tiers (incl. Non-RT). Solved (not hand-picked) against
    % the current catalog to hit an explicit per-model admission target
    % rather than just touching cleanly at a tier boundary -- a hard 0%
    % exclusion (as a narrower range would give M1) is worse than mere
    % disadvantage, since any DU node M1 occupies would then guarantee
    % that request's failure with no possible lucky draw. Widest range of
    % the three profiles on both axes, by design: this is the profile that
    % should punish a cheap/low-accuracy deployment the hardest. Joint
    % (accuracy AND F1) pass rates against the current catalog: M1~5%,
    % M3=M7~20%, M2~36%, M5~42%, M8~48%, M4~62%, M6~94%.
    RP(1).name          = "FastFlag";
    RP(1).latencyRanges = ff_range;      % supplied by the active policy
    RP(1).accRange      = [0.700, 0.960];
    RP(1).f1Range       = [0.650, 0.900];

    % --------------- ContextAware (moderate) ----------
    % Same shape as FastFlag but a real middle ground, not "medium
    % difficulty" for its own sake: this profile's job is to make *where*
    % a model sits matter, so its accuracy/F1 gate needs to be loose enough
    % that placement, not the accuracy gate itself, decides most outcomes.
    % M1 sits below this range on both axes (always excluded); every other
    % model clears it at least probabilistically.
    RP(2).name          = "ContextAware";
    RP(2).latencyRanges = ca_range;
    RP(2).accRange      = [0.670, 0.920];
    RP(2).f1Range       = [0.600, 0.870];

    % --------------- DeepAnalytics (loose) -----------
    % Narrowest range of the three, by design: this profile is the control
    % variable -- it should stay high and move only when something
    % structural breaks (chiefly M1's presence at a covered node), not
    % gradually track cost pressure the way FastFlag does. Every model
    % except M1 clears this range unconditionally.
    RP(3).name          = "DeepAnalytics";
    RP(3).latencyRanges = da_range;
    RP(3).accRange      = [0.730, 0.830];
    RP(3).f1Range       = [0.680, 0.780];

    % ---------- 3) Optional sanity checks (defensive) ----------
    % These ensure your chosen caps never exclude the intended “native heroes”.
    % Comment out if you prefer silent failure.
    % No FastFlag assert for M7: FastFlag deliberately excludes M7 (see the
    % FastFlag block above) -- checking it here would fail by design.
    m8_acc = 0.89; m8_f1 = 0.84;
    assert(m8_acc >= RP(1).accRange(1) && m8_f1 >= RP(1).f1Range(1), ...
        'FF caps too strict for M8 (Non-RT).');
    m7_acc = 0.84; m7_f1 = 0.79;
    assert(m7_acc >= RP(2).accRange(1) && m7_f1 >= RP(2).f1Range(1), ...
        'CA caps too strict for M7 (Non-RT).');
    assert(m7_acc >= RP(3).accRange(1) && m7_f1 >= RP(3).f1Range(1), ...
        'DA caps too strict for M7 (Non-RT).');
end

