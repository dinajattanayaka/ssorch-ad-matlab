function [run_summary, sol, requests, topo, cpu_consump_values, has_input] = algo_bw_highspy( ...
                        rngSeed, perf_w_frac, cpu_w_frac, base_weight_budget, ...
                        du_kpi_at_cu, num_of_max_models, kpi_config_policy, detect_config_policy,  ad_scenario, ...
                        scope_label, scope_overrides, baseline_method, bw_set, solver_python)
%ALGO_BW_HIGHSPY  The baseline_comparison run at a bandwidth set, with HiGHS called through highspy.
%
%   Fork of algo_baseline_comparison.m for the tighter-bandwidth runs, at both bandwidth sets.
%   Differences from the source:
%     1. New input bw_set (default 'tight'). It changes only the link caps of the cap preset:
%        'tight' keeps them, 'reduced60' sets every link cap to 60% of 'tight' (E2/F1 180,
%        O1/A1 30 kbps). Every row gets BWSet; the rows of feasible runs also get
%        BWCap_E2/F1/O1/A1.
%     2. New last input solver_python (required): the Python executable with NumPy and highspy.
%        The MILP-based methods call solve_milp_highspy.m (the model of solve_milp.m, solved by
%        HiGHS 1.12 through highs_solve.py) instead of solve_milp.m, because intlinprog's bundled
%        HiGHS 1.7.1 returned non-optimal solutions marked optimal on some of these models.
%        The solver-free methods run as before.
%     3. Result files start with result_bw_highspy and always carry _bw_<set>, 'tight' included.
%     4. Every row, the infeasible rows included, gets Solver ("highspy", or "none" for the
%        solver-free methods) and SolverVersion (for example "HiGHS-1.12.0", or "none").
%     5. A row is appended to an existing result file only if its header equals the file's;
%        otherwise the run stops, instead of writing a row under the wrong columns.
%   Keep the rest in sync with algo_baseline_comparison.m, whose header lists its own differences
%   from algo_rand_topo_w_dist.m.
% ------------------------------------------------------------------------------

    if nargin < 5  || isempty(du_kpi_at_cu),         du_kpi_at_cu = true; end
    if nargin < 6  || isempty(num_of_max_models),    num_of_max_models = 1; end
    if nargin < 7  || isempty(kpi_config_policy),    kpi_config_policy = 'per_model'; end
    if nargin < 8  || isempty(detect_config_policy), detect_config_policy = 'edge_tight'; end
    if nargin < 9  || isempty(ad_scenario),          ad_scenario = 'broad'; end
    if nargin < 10 || isempty(scope_label),          scope_label = 'balanced'; end
    if nargin < 11, scope_overrides = struct(); end
    if nargin < 12 || isempty(baseline_method), baseline_method = 'ssorch'; end
    if nargin < 13 || isempty(bw_set),          bw_set = 'tight'; end
    if nargin < 14 || isempty(solver_python)
        error('algo_bw_highspy:python', 'solver_python (the Python executable with NumPy and highspy) is required.');
    end
    baseline_method = lower(char(baseline_method));   % one spelling for the file names and the BaselineMethod column
    bw_set = lower(char(bw_set));                     % same for the BWSet column and the file-name suffix
    % Methods that build the plan without a solver (baseline_heuristic.m); keep in sync with it.
    heuristic_methods = {'greedy', 'greedy_priority', 'greedy_priority_exchange', 'random', 'rule_light', 'rule_heavy'};

    % Seed the RNG (only once, here)
    rng(rngSeed, 'twister')
      

   
    %% 1.1) Misc Parameters
    K = 4;    % Number of hierarchical deployment levels
    J = 4;        % 1=E2, 2=A1, 3=O1, 4=F1
    % num_of_max_models (Q_n, Eq.(4)'s per-node model cap) is now a function
    % input, defaulted above (nargin<6 -> 1) rather than hardcoded here.

    high_prio_frac = 0.25;
    
    accuracy_sign = 1;
    f1_score_sign = 1;
    
    accuracy_perf_weight = 1;
    f1_perf_weight = 1;

    % === Build KPI registry(authoritative source of K and groups) ===
    registry  = build_kpi_registry();
    tot_kpis  = registry.tot_kpis;
    
    
    
    %% 1.2) Node related paramters
    
    % Defining different type of nodes (
    %   • Only one Non-RT RIC)
    %   • numCU ≥ numNearRT
    %   • numDU ≥ numCU
    num_nonRT = 1; % Always 1
    num_nearRT = 4;
    num_cu = 10;
    num_du = 30;
    
    deact_mode = "reparent"; %"cascade" or "reparent"
    deact_node_frac = 0;     % Fraction of nodes to be deactivated
    considered_deact_levels = [3,4]; % subset of [2,3,4] or [3,4]
    
    
    % ================== Capacity Presets (pick one) ================== %
    % Goal: increase pressure / concentration.
    % Notes:
    % - Units match your current setup (CPU = abstract cores; BW = kbps).
    % - init_cpu_range only affects nodes that were inactive at start.
    % - init cost applies at most once per host, whatever the number of models it hosts.
    
    cap_preset = 'tight';   % options: 'moderate', 'tight', 'aggressive'
    
    switch cap_preset
        case 'moderate'
            % ~15–30% tighter than your current caps; good first step if util is low
            cpu_threshold_range = [220, 100, 48, 32];   % [NonRT, NearRT, CU, DU]

            % init_cpu_range recalibrated 2026-09-16 (3) to the same
            % reactivation-cost-fraction trend 'tight' uses (finding #32):
            % the physical story -- reactivation cost scales with how many
            % downstream relationships a tier has to restore on wake-up,
            % root > hub > intermediate > leaf -- is a property of the nodes
            % and their relationships, not of any one preset's CPU budget,
            % so the same fractions apply here against this preset's own
            % cpu_threshold_range: DU 32.1% / CU 45.0% / NearRT 50.0% /
            % NonRT 57.3% -> 10/22/50/126.
            init_cpu_range      = [126,  50,  22,  10];
    
            % Bandwidth caps (family-level). Recalibrated 2026-09-16, same
            % worst-case anchor as 'tight' (144 Kbps E2/F1, 18 Kbps O1) but
            % at ~3x margin instead of ~2x -- looser than 'tight', still
            % comfortably non-binding, a softer starting point.
            e2_nearRT_cu    = 450;
            e2_nearRT_du    = 450;
            f1_cu_du        = 450;
            a1_nonRT_nearRT = 60;
            o1_nonRT_nearRT = 60;
            o1_nonRT_cu     = 60;
            o1_nonRT_du     = 60;

        case 'tight'
            % ~30-40% tighter overall; drives noticeable contention at E2/F1 and CU/DU CPU.
            % Non-RT/Near-RT/CU keep the same halving cascade as before
            % (192/96/48). DU is deliberately NOT part of that cascade
            % (28->10, not 24): DU is structurally self-coverage only, so
            % its utilization is an exact cost/capacity ratio with no other
            % contribution -- real texture there needs a real binding cap,
            % unlike Non-RT/CU whose slack comes from latency-dominance or
            % headroom, not a cap that's actually binding.
            cpu_threshold_range = [192, 96, 48, 10];
            % Reactivation cost as a fraction of each tier's own capacity
            % now runs DU(40%) > CU(37.5%) > NearRT(31.2%) > NonRT(23.4%) --
            % grounded in elasticity, not hierarchy: central infrastructure
            % (Non-RT, Near-RT) is elastic/virtualized and provisions new
            % capacity cheaply on demand, so its fractional reactivation
            % burden is lowest; edge infrastructure (DU) can't, so it
            % carries the highest fraction despite the smallest absolute
            % capacity. Absolute values still follow capacity headroom
            % directly (Non-RT safely absorbs the largest absolute
            % reactivation cost, 45, even at its low fractional one).
            init_cpu_range      = [45, 30, 18, 4];

            % Recalibrated 2026-09-16 against real worst-case per-link demand
            % under the new kpi_weight/base_rates rate model (a solver-free
            % script found every E2/O1/F1 link in this topology carries
            % exactly one node's own telemetry -- a tree, no multi-source
            % aggregation -- so "worst case" is an exact, not a sampled,
            % bound): E2 worst case = 216 Kbps (M6) and F1 worst case = 144
            % Kbps (M4), both E2-class KPIs, weight 3; O1 worst case = 20 Kbps
            % (M8; DU_O1/CU_O1 class, weight 1, only M7/M8). Caps set above
            % that worst case, so bandwidth still never excludes a placement
            % (deliberate: bandwidth is reported as a real axis, not
            % engineered into a model-exclusion gate like latency/CPU,
            % since this topology's per-link demand doesn't scale with
            % fan-out/centralization the way CPU's does) -- while being far
            % tighter than the old paper-stated values, so utilization is
            % non-degenerate to report (R2-8a). E2/F1 = 300 (same data
            % class, no reason to differ; 300 also sits
            % near the low end of Groen et al.'s measured E2 KPM-traffic
            % range, 200 Kbps-3.5 Mbps -- read as "this AD-specific slice of
            % the interface," not the interface's full capacity). O1/A1 =
            % 50 (O1 has no literature anchor, still an open gap; A1 is
            % mathematically inert -- no registry KPI group is A1-native
            % and topo.sigma itself is all-zero for A1 in this design, so
            % its value can never affect any constraint regardless of what
            % it's set to -- kept equal to O1 purely so it doesn't read as
            % an oversight).
            e2_nearRT_cu    = 300;
            e2_nearRT_du    = 300;
            f1_cu_du        = 300;
            a1_nonRT_nearRT = 50;
            o1_nonRT_nearRT = 50;
            o1_nonRT_cu     = 50;
            o1_nonRT_du     = 50;

        case 'aggressive'
            % Stress-test / saturation runs; expect binding constraints frequently
            cpu_threshold_range = [160, 72, 32, 24];

            % init_cpu_range recalibrated 2026-09-16 (3), same reasoning and
            % same target fractions as 'moderate' above (finding #32's
            % trend, applied against this preset's own cpu_threshold_range:
            % DU 33.3% / CU 43.8% / NearRT 50.0% / NonRT 57.5% -> 8/14/36/92).
            % Supersedes the old "heavier cold-start penalty" framing below,
            % which was never actually just "heavier": the old NearRT value
            % (80) exceeded this preset's own NearRT cap (72) outright,
            % making Near-RT reactivation structurally infeasible under
            % 'aggressive' regardless of what else a run needed -- silent
            % since deact_node_frac=0 today, but a landmine the moment node
            % deactivation is exercised under this preset. 36 < 72 restores
            % genuine feasibility with headroom for actual model cost.
            init_cpu_range      = [92, 36, 14, 8];

            % Recalibrated 2026-09-16, deliberately below (not a margin
            % above) real worst-case per-link demand -- this preset's own
            % purpose is to force real binding constraints, unlike 'tight'.
            % Per-model E2/F1 demand on a single link only takes 5 discrete
            % values (24/72/96/132/144 Kbps for M1/M3/M2,M5/M4/M6); 100
            % sits between 96 and 132, excluding M4/M6 (the "expensive
            % sibling" of the CU and nRT native pairs) from any single-
            % source link while M1/M2/M3/M5 stay admitted. O1 similarly
            % only takes 12/18 (M7/M8); 15 excludes M8, admits M7.
            e2_nearRT_cu    = 100;
            e2_nearRT_du    = 100;
            f1_cu_du        = 100;
            a1_nonRT_nearRT = 15;
            o1_nonRT_nearRT = 15;
            o1_nonRT_cu     = 15;
            o1_nonRT_du     = 15;
    end

    % Bandwidth-cap set: changes only the link caps of the preset above
    % ('tight' keeps them). E2 applies to both E2 link types and O1 to all
    % three O1 link types. New sets are added here.
    switch bw_set
        case 'tight'
            % keep the preset's link caps
        case 'reduced60'
            % Every link cap at 60% of 'tight'. Each link carries one node's
            % KPMs, so a cap only decides which coverage options fit: at 180
            % kbps, M6 hosted at a Near-RT RIC can no longer cover another
            % node (216 kbps); every other option still fits (M5 156 on E2,
            % M4 at a CU 144 on F1, M8 20 on O1). The CPU caps do not change.
            assert(strcmp(cap_preset, 'tight'), 'Bandwidth set "reduced60" is defined against the ''tight'' preset.');
            e2_nearRT_cu    = 180;
            e2_nearRT_du    = 180;
            f1_cu_du        = 180;
            a1_nonRT_nearRT = 30;
            o1_nonRT_nearRT = 30;
            o1_nonRT_cu     = 30;
            o1_nonRT_du     = 30;
        otherwise
            error('algo_bw_highspy:bwSet', 'Unknown bandwidth set "%s".', bw_set);
    end
    assert(e2_nearRT_cu == e2_nearRT_du && o1_nonRT_cu == o1_nonRT_du && o1_nonRT_cu == o1_nonRT_nearRT, ...
        'The bandwidth set must give one E2 cap and one O1 cap.');
    % File-name suffix of the set, 'tight' included (keeps the two sets' rows apart)
    bw_tag = ['_bw_' bw_set];



    %% 1.3) Model related parameters
    
    % M must be 8 and tot_kpis should be registry.tot_kpis in your new setup
    M = 8;
    
    % Abstract CPU units per *deployed model* (8×1). Set jointly across all
    % 8 models by a diet-size-aware search, not per-model hand-tuning --
    % the lever that makes each Lite/Deep pair (M1/M2, M3/M4, M5/M6, M7/M8)
    % cross from Lite- to Deep-preferred at a staggered point across the
    % objective's cost/performance weight simplex, rather than all
    % flipping together (which would make a weight sweep show one global
    % transition instead of four independently-legible ones). Diet size is
    % what justifies the one apparent accuracy-cost "inversion" here (M3
    % costing more than M2 despite similar/lower raw accuracy -- M3's own
    % KPI diet is double M2's).
    cpu_consump_values = [ ...
        2;  % M1 DU-Lite
        5;  % M2 DU-Deep
        8;  % M3 CU-Lite
        10; % M4 CU-Cross
        11; % M5 nRT-Lite
        15; % M6 nRT-Ctrl/Mob
        5;  % M7 Non-RT-Baseline
        8   % M8 Non-RT-Audit
        ];

    % Base per-KPI-STREAM rate (kbps), ordered by model: how much detail a
    % model wants per individual KPI stream it subscribes to -- independent
    % of how many streams it needs (diet size, via kpi_need) or how many
    % nodes it's covering (fan-out, via beta); both of those already scale
    % the total bandwidth bill on their own. Tied directly to
    % cpu_consump_values (not an independently-chosen number): a model
    % doing deeper processing requests a richer per-stream feed to support
    % that depth -- the same "sophistication" signal already grounded for
    % the CPU catalog above, reused rather than re-derived.
    % [M1 DU-Lite, M2 DU-Deep, M3 CU-Lite, M4 CU-Cross, M5 nRT-Lite, M6 nRT-Ctrl, M7 Non-RT-Base, M8 Non-RT-Audit]
    % Coefficient lowered 1.5->1.2: M6's CPU cost nearly doubling above
    % (part of the catalog re-derivation) had eroded the 'tight' bandwidth
    % preset's margin on the E2/F1 interfaces from ~2x to ~1.09x above real
    % worst-case demand; 1.2 restores comfortable headroom without
    % touching the cap values themselves.
    base_rates = round(1.2 * cpu_consump_values);   % [2 6 10 12 13 18 6 10]

    % Per-KPI weight: a property of the KPI's own source type, not the
    % model -- E2-class KPIs (DU_E2/CU_E2) are near-real-time raw
    % telemetry; O1-class KPIs (DU_O1/CU_O1) are periodic aggregates
    % and alarm counts; RIC_NATIVE/NONRT_NATIVE
    % never route over any interface (kpi_ifc_mask has no column for
    % them), so their weight never affects any bandwidth constraint --
    % left at the O1-class value as an inert default rather than a
    % separately-justified number.
    E2_kpi_weight = 3;
    O1_kpi_weight = 1;
    kpi_weight = ones(1, tot_kpis) * O1_kpi_weight;
    kpi_weight([registry.idx.DU_E2, registry.idx.CU_E2]) = E2_kpi_weight;
    data_rate_values = base_rates * kpi_weight;    % (8 × tot_kpis) outer product


    % Accuracy (monotone ↑ within each native pair; M3 is the one model
    % whose accuracy moved as part of the joint catalog search above -- a
    % small, deliberate +0.01 bump, not independent of the CPU values).
    accuracy_values = [ ...
        0.80;  % M1 DU-Lite
        0.87;  % M2 DU-Deep
        0.85;  % M3 CU-Lite
        0.91;  % M4 CU-Cross
        0.88;  % M5 nRT-Lite
        0.95;  % M6 nRT-Ctrl/Mob
        0.84;  % M7 Non-RT-Baseline
        0.89   % M8 Non-RT-Audit
        ];

    % F1 (monotone ↑ within each native pair; M3 +0.01, same as accuracy above).
    f1_score_values = [ ...
        0.75;  % M1 DU-Lite
        0.82;  % M2 DU-Deep
        0.80;  % M3 CU-Lite
        0.86;  % M4 CU-Cross
        0.83;  % M5 nRT-Lite
        0.90;  % M6 nRT-Ctrl/Mob
        0.79;  % M7 Non-RT-Baseline
        0.84   % M8 Non-RT-Audit
        ];
    
    
    %% 1.4) Build fallback profile and request profiles 
    
    DP = configure_detection_policy(detect_config_policy);   % 'nrt_band | 'edge_tight' | 'nonrt_band'
    latency_range    = DP.latency_range;
    fallback_profile = DP.fallback_profile;
    req_profiles     = DP.req_profiles;
    
    
    
    
    %% 1.5) Requst-related paramters
    
    % R raised 9->30: at R=9, RequestFulfillmentRate only had 10 possible
    % values (0/9...9/9) and each profile only 4 (0/3...3/3) -- an outcome-
    % space ceiling coarser than the weight-sweep grid itself, which could
    % flatten results regardless of how well-designed the thresholds are.
    % Re-checked cheap at this scale (R=9/15/21/30/36/42, 96 real solves):
    % solve time stays flat, R=9 shows the widest seed-to-seed swings (up
    % to 100pp), R=36/42's extra granularity over R=30 is real but marginal.
    R = 30;  % Total number of request
    num_req_profiles = 3;

    % 2) Request per each profile (must sum to R)
    req_profileMix = struct( ...
        'pIdx' , {1, 2, 3}, ...
        'count', {10, 10, 10}    ...
        );
    
    
    % 3) Select the prority profile

    % % priorityConfig = struct('method', 'uniform');

    % Value/priority is intentionally decoupled from request profile
    % (assigned via its own independent random draw in
    % generate_scoped_requests.m, not tied to profile_index) -- isolating
    % the demand-composition effect (how much each profile costs to admit)
    % from any priority confound. Discuss further if needed, e.g. if a
    % reviewer wants an explicit urgency-correlates-with-value story.
    req_priorityConfig = struct( ...
        'method',     'mixture', ...
        'highFrac',   high_prio_frac, ...
        'highRange',  [0.6, 1.0], ...
        'lowRange',   [0.1, 0.5] ...
        );
    
    
    %% 2) Build a random topology
    
    BWLimits   = struct(...
        'E2_nearRT_CU',e2_nearRT_cu, ...
        'E2_nearRT_DU',e2_nearRT_du,...
        'A1_nonRT_nearRT',a1_nonRT_nearRT,...
        'O1_nonRT_nearRT',o1_nonRT_nearRT, ...
        'O1_nonRT_CU',o1_nonRT_cu, ...
        'O1_nonRT_DU',o1_nonRT_du,...
        'F1_CU_DU',f1_cu_du);
    
    CPULimits  = struct('nonRT',cpu_threshold_range(1),'nearRT',cpu_threshold_range(2),'CU',cpu_threshold_range(3),'DU',cpu_threshold_range(4));
    InitCPULimits = struct('nonRT',init_cpu_range(1),'nearRT',init_cpu_range(2),'CU',init_cpu_range(3),'DU',init_cpu_range(4));
    
    
    topo       = generate_topology(num_nearRT, num_cu, num_du, CPULimits, InitCPULimits, BWLimits, J);
    
    
    %     topo.interfaces:    N x N x J binary adjacency for {E2,A1,O1,F1}
    %     topo.sigma:         N x N x J x D x N path‐inclusion tensor  (currently
    %     we take D = N)
    %     topo.cpu_threshold:     N x 1 vector of available CPU cores
    %     topo.init_cpu_values: N x 1 vector of intitla cores needed to activate
    %     topo.bw_threshold:  N x N x J numeric matrix of bandwidth limits
    %     topo.level:         N x 1 vector indicating node level (1–4)
    %     topo.N:             Total number of nodes
    %     topo.D:             Total number of source nodes
    %     topo.source_nodes:     D x 1 mapping of sources to physical nodes
    
    
    % Update topology to have some inactive nodes
    [topo_active, active_nodes] = select_active_nodes(topo, deact_node_frac, considered_deact_levels, deact_mode);

    %     topo_active     – modified copy of topo: interfaces/sigma are NOT
    %                       zeroed for deactivated nodes (a deactivated node
    %                       keeps its full link fabric, unchanged) — the only
    %                       change select_active_nodes makes is *rewiring*
    %                       still-live children away from a dead parent, to
    %                       preserve connectivity as if the failure were
    %                       physically real.
    %     active_nodes    – N×1 logical mask (true=kept, false=deactivated)
    %
    %     NOTE: everything below this point (get_sec_coverage, the KPI-source/
    %     availability build, the sigma-based reachability loop, solve_milp,
    %     check_feasibility) uses `topo`, not `topo_active` — only
    %     `active_nodes` is consumed downstream (hosting-gating and CPU-cost
    %     terms). So a deactivated node currently means "can't host without
    %     paying a reactivation cost, but still needs coverage and still
    %     produces its full telemetry" — a pure economic/hosting toggle, not a
    %     topology change. `select_active_nodes`'s rewiring of survivors is
    %     real code with real behavior, but its output is not currently read
    %     by anything that computes a result; if a future experiment wants
    %     deactivation to mean an actual topology restructuring, this is the
    %     point where `topo` would need to become `topo_active` throughout.
    %     Until then, don't describe results from this pipeline as showing
    %     "coverage re-routing" or "failover" when a node goes inactive —
    %     nothing downstream of this call currently reflects that.


    % Compute ACTUAL realized deactivation fractions:
    % Overall (relative to ALL nodes)
    actual_deact_frac_all = (topo.N - sum(active_nodes)) / max(1, topo.N);
    % Eligible-only (relative to tiers you targeted)
    elig_mask = ismember(topo.level, considered_deact_levels);
    eligible_total = sum(elig_mask);
    eligible_off   = sum(~active_nodes & elig_mask);
    actual_deact_frac_eligible = eligible_off / max(1, eligible_total);


    
    
    % Update the parameters
    N = topo.N;
    D = topo.D;
    
    
    % Defining maximum possible models per node
    max_models_per_node = ones(N,1) * num_of_max_models;
    
    
    
    % Every Near-RT has at least one E2 neighbor (either CU or DU)
    nr_has_e2 = any(topo.interfaces(:, topo.level==2, 1), 1);  % inbound to nRT on E2
    assert(all(nr_has_e2), 'Some Near-RT nodes have no E2 neighbors.');
    
    % Every CU has at least one F1 DU neighbor
    cu_has_f1 = any(topo.interfaces(topo.level==4, topo.level==3, 4), 1); % DU->CU
    assert(all(cu_has_f1), 'Some CU nodes have no F1 DU neighbors.');
    
    % σ sanity: DU→CU on F1 exists for at least one (d,n) pair whenever the link exists
    has_sigma_f1 = any(any(any(topo.sigma(:,:,4,:,:),4),5),1); % any DU→CU σ along F1
    assert(any(has_sigma_f1,'all'), 'σ contains no DU→CU F1 paths.');
    
    
    %% 3) Visualize it
    % visualize_topology(topo);
    % visualize_topology(topo_active);
    
    
    %% 4) Define original threshold values
    
    org = generate_fallback_thresholds(topo, fallback_profile);
    
    %   org.latency_threshold(n)  is the fallback latency cap on node n,
    %   org.accuracy_threshold(n) is the fallback accuracy cap on node n,
    %   org.f1_threshold(n)       is the fallback F1 cap on node n,
    %   org.nodeProfileIdx(n)     tells you which profile node n drew from.
    
    
    %% 5) Define source of KPIs
    
    % 1) Sources (once per topology)
    omega = build_kpi_sources(topo, registry, D);  % defaults honor registry origins
    
    % 2) KPI needs (per scenario)
    %    mode: "per_model" | "tier_uniform"
    %    du_kpi_at_cu: true | false  (your Analysis-2 availability switch)
    %    ad_scenario : "broad" | "ue_attack"
    [kpi_need, notes] = make_kpi_config(kpi_config_policy, du_kpi_at_cu, registry, [], ad_scenario);
    
    
    % 3) Host-side availability (policy-level gating)
    % D==N identity:
    [kpi_avail, omega_avail_policy] = build_kpi_availability(topo, registry, omega, du_kpi_at_cu);
    
    % % % Custom mapping (D~=N):
    % % [kpi_avail, omega_avail_policy] = build_kpi_availability(topo, registry, omega, du_kpi_at_cu, source_nodes);
    
    
    %   kpi_avail           : K × N  boolean, host-level policy: may host n consume KPI k?
    %   omega_avail_policy  : D × N  boolean, source→host policy: may source d send ANY
    %                       allowed KPI to host n? (computed from omega & kpi_avail)
    
    
    %% 6) Define security coverage 
    
    coverage_flags = DP.flags;                            % start from latency policy flags
    coverage_flags.allow_cu_cover_du = du_kpi_at_cu;      % << tie to  Analysis-2 switch
    
    sec_coverage = get_sec_coverage(topo, M, coverage_flags);
    
    
    % 1) KPI-aware coverage gate (per-KPI, per-interface, shape-safe)

    Jloc = size(topo.sigma,3);  % expect 4: 1=E2,2=A1,3=O1,4=F1
    idx  = registry.idx;
    kpi_ifc_mask = false(tot_kpis, Jloc);

    % Helper to get ids safely if a group exists
    getIds = @(g) getfield_or_empty(idx, g);

    % --- E2: DU/CU radio & RRC/NGAP KPMs ---
    E2_sets = [ getIds('DU_E2') getIds('CU_E2') ];
    kpi_ifc_mask(E2_sets, 1) = true;

    % --- A1: no registry group is A1-native under the current (Option C)
    % diet design — E2 groups ride E2, O1 groups ride O1, native groups never
    % leave their origin node. Column intentionally left all-false.

    % --- O1: DU/CU coarse PM/FM aggregates. NONRT_NATIVE is not included —
    % it originates at the Non-RT node itself and never needs to traverse O1
    % to reach it, and per Option C it is never consumed anywhere else. ---
    O1_sets = [ getIds('DU_O1') getIds('CU_O1') ];
    kpi_ifc_mask(O1_sets, 3) = true;

    % --- F1: DU↔CU internal; open DU→CU for DU_E2 when sharing ON ---
    if du_kpi_at_cu
        F1_sets = getIds('DU_E2');
        kpi_ifc_mask(F1_sets, 4) = true;
    end



    % 2) Initialize outputs
    omega_avail_ifc = false(D, N);              % D×N (per-interface reach)
    kpi_reach       = false(tot_kpis, N);       % K×N (aggregate: does KPI k reach host n from ANY source)
    reach_by_source = false(tot_kpis, D, N);    % K×D×N (per-source: does KPI k FROM SOURCE d reach host n)


    % 3) Compute reach respecting interface AND sigma paths.
    for d = 1:D
        od = omega(:,d) > 0;                    % K×1 produced by source d
        for n = 1:N


            allowed = kpi_avail(:,n);           % K×1 (host policy for KPIs)

            % 1) Always handle local self-consumption first (d==n),
            %    still respecting per-KPI policy via 'allowed'.
            if d == n
                cons_local = (od & allowed);    % K×1
                if any(cons_local)
                    omega_avail_ifc(d,n) = true;
                    kpi_reach(:,n) = kpi_reach(:,n) | cons_local;
                    reach_by_source(:,d,n) = reach_by_source(:,d,n) | cons_local;
                end
            end

            % 2) For non-local (or additional) paths, bail out early if policy forbids.
            if ~omega_avail_policy(d,n), continue; end


            % 3) Interface/path handling (E2/A1/O1/F1) using sigma
            % Paths by interface: Jloc×1 logical
            path_ifc = squeeze(any(any(topo.sigma(:,:,:,d,n),1),2));
            if isempty(path_ifc), continue; end


            % Check each interface j; ensure via_ifc is K×1
            for j = 1:Jloc
                if ~path_ifc(j), continue; end
                via_ifc = kpi_ifc_mask(:, j);   % K×1
                cons = od & allowed & via_ifc;  % K×1
                if any(cons)
                    omega_avail_ifc(d,n) = true;
                    kpi_reach(:,n) = kpi_reach(:,n) | cons;
                    reach_by_source(:,d,n) = reach_by_source(:,d,n) | cons;
                end
            end
        end
    end

    % 4) Use the stricter availability/reach
    % Combine: must satisfy both policy gating AND interface/path reachability
    omega_avail = omega_avail_ifc & omega_avail_policy;              % D×N logical

    % 5) Coverage gate — condition (2) has two parts, both required:
    %   (a) the model's FULL diet (kpi_need(m,:), unrestricted) must reach the
    %       host, from any source — this is host-only and cov-independent; it's
    %       what makes a host functionally capable of running model m at all,
    %       and is exactly what pins M5/M6 to Near-RT-only, M7/M8 to Non-RT-only,
    %       etc. (RIC_NATIVE/NONRT_NATIVE never reach anywhere but their own tier).
    %   (b) the SUBSET of the diet whose origin tier equals cov's own tier must
    %       reach the host specifically FROM cov (not merely the KPI type from
    %       anywhere) — this is the per-covered-node refinement (Approach 1),
    %       and is what decides WHICH nodes an already-functioning host can
    %       validly claim to cover. Since D==N and source d sits at node d,
    %       "cov's own instance" is exactly reach_by_source(:,cov,:).
    % Dropping (a) would let a model self-cover a node whose tier happens to
    % match one component of a multi-tier diet, even though the model can
    % never actually function there (e.g. M5 "covering" a DU it's hosted at,
    % without CU_E2/RIC_NATIVE ever reaching that DU) — condition (a) blocks
    % that regardless of what (b) alone would allow.
    req_cnt_full = sum(kpi_need, 2);                                % M×1
    present_cnt_full = double(kpi_need) * double(kpi_reach);        % M×N
    has_input_full_ok = bsxfun(@eq, present_cnt_full, req_cnt_full) & (req_cnt_full > 0);  % M×N

    kpi_src_level = [registry.kpis.src_level];         % 1×K
    TierMatch = (kpi_src_level(:) == topo.level(:)');  % K×N: TierMatch(k,n) iff KPI k's origin tier == level(n)

    has_input = false(M, N, N);   % M × host × covered
    for cov = 1:N
        needed_at_tier = kpi_need & TierMatch(:,cov)';         % M×K: diet restricted to cov's tier
        req_cnt  = sum(needed_at_tier, 2);                     % M×1
        reach_cov = reshape(reach_by_source(:,cov,:), tot_kpis, N);  % K×N
        present_cnt = double(needed_at_tier) * double(reach_cov);    % M×N
        % req_cnt==0 means this model has no data-source basis for cov's tier
        % at all (e.g. M5/M6 covering a Non-RT node) — correctly false, not
        % vacuously true.
        has_input(:,:,cov) = has_input_full_ok & bsxfun(@eq, present_cnt, req_cnt) & (req_cnt > 0);
    end

    % 6) Gate coverage: models with no (per-covered-node) input cannot cover it
    sec_coverage_avail = sec_coverage & has_input;


    ok_coverable = all(arrayfun(@(t) any(sec_coverage_avail(:,:,t),'all'), 1:N));
    assert(ok_coverable, 'Some node has no feasible (m,host) to cover it under sec_coverage_avail.');
    
    
    
    
    
    % 6) Sanity checks

    idx = registry.idx;
    getIds = @(g) getfield_or_empty(idx, g);

    ids_du_e2 = getIds('DU_E2');

    % 1) M1 uses only the DU_E2 group (matches make_kpi_config.m's M1 diet exactly)
    bad_M1 = any(kpi_need(1, setdiff(1:registry.tot_kpis, ids_du_e2)));
    assert(~bad_M1, 'M1 pulls KPIs outside DU_E2.');

    % 2) DU_E2 (E2-carried) must not reach Non-RT — DU_O1 is the group meant
    % to reach Non-RT (via O1), so it is deliberately excluded from this check.
    nonrt = find(topo.level == 1);
    if ~isempty(nonrt) && ~isempty(ids_du_e2)
        assert(~any(kpi_reach(ids_du_e2, nonrt), 'all'), ...
            'DU_E2 KPIs should not reach Non-RT.');
    end

    % 3) M1 has no inputs at Non-RT, for any covered node
    if ~isempty(nonrt)
        assert(~any(has_input(1, nonrt, :), 'all'), 'M1 should have no inputs at Non-RT.');
    end

    % 4) If sharing OFF, CU models request no DU_E2
    if ~du_kpi_at_cu && ~isempty(ids_du_e2)
        assert(~any(kpi_need([3 4], ids_du_e2), 'all'), ...
            'CU models request DU_E2 KPIs while sharing OFF.');
    end

    % (Optional) registry presence sanity
    need_groups = ["DU_E2","CU_E2","RIC_NATIVE","DU_O1","CU_O1","NONRT_NATIVE"];
    has_all = all(isfield(registry.idx, cellstr(need_groups)));
    assert(has_all, 'Registry must expose all six groups: DU_E2, CU_E2, RIC_NATIVE, DU_O1, CU_O1, NONRT_NATIVE.');
    
    
    
    
    %% 7) Latency values per node per model
    
    latency_values = zeros(M, N);
    for lvl = 1:K
        nodes = find(topo.level==lvl);
        for m = 1:M
            latency_values(m,nodes) = latency_range(lvl, m);
        end
    end
    
    
    %% 8) Generate requests
    
    scope_config = pick_scope(scope_label, scope_overrides, topo);
    
    requests = generate_scoped_requests( ...
        topo, org, R, req_profiles, req_profileMix, req_priorityConfig, ...
        scope_config, []);
    
    % requests.value : R x 1 priority vector
    % requests.lat_threshold : R x N latency thresholds
    % requests.acc_threshold : R x N accuracy thresholds
    % requests.f1_threshold : R x N F1 thresholds
    % requests.is_high      : R × 1 logical

    if isfield(requests,'is_high') && ~isempty(requests.is_high)
        assert(numel(requests.is_high) == R, ...
            'requests.is_high length mismatch (expected %d, got %d).', R, numel(requests.is_high));
        actual_high_prio_frac = sum(requests.is_high(:)) / max(1, R);
    else
        actual_high_prio_frac = NaN;  % generator did not surface flags
    end

    
    %% 9) Parameters of the objective
    
    % 1) Denominator calculations
    % D_req: a fixed, scenario-independent bound (R times the ceiling of
    % the priority-sampling range), not the realized sum of this run's
    % randomly-drawn request values -- the old sum-of-realized-values
    % formula wasn't comparable seed-to-seed or across different R, the
    % same category of problem the D_cpu bound below already avoided.
    D_req = R * req_priorityConfig.highRange(2);

    % D_perf/D_cpu: tier-aware achievable bounds, replacing a single
    % catalog-wide max applied uniformly to every node regardless of tier.
    % A catalog-wide max assumes any of the N nodes could host the single
    % most expensive/highest-accuracy model in the whole 8-model catalog --
    % structurally impossible outside the 4 Near-RT nodes, since each
    % model's KPI diet only reaches a specific subset of tiers (e.g. M1/M2
    % can cover a DU node but never a CU or Near-RT one, regardless of
    % accuracy/F1/latency/capacity -- a hard diet fact, not a threshold
    % effect). The per-tier max below uses each tier's own real ceiling --
    % the most expensive/highest-accuracy model that tier can actually
    % reach.
    %   "Reach" means COVERING eligibility -- read directly off
    %   sec_coverage_avail (section 6 above), not HOSTING eligibility
    %   (DP.allowed_levels/Table 4, which gates where a model may be
    %   deployed, not what it may cover once deployed elsewhere) and not
    %   re-derived by hand, so this can't silently drift back to a
    %   hosting-based answer the next time the catalog changes. A Near-RT-
    %   hosted M6 covers CU/DU nodes directly over E2 even though Table 4
    %   restricts M6 to Near-RT hosting -- so M6, not CU/DU's own best
    %   native model (M4/M2), comes out as each tier's real ceiling.
    %   Depends on du_kpi_at_cu (since sec_coverage_avail does), taken
    %   as-is rather than forced invariant across it: for the current
    %   catalog this is inert (M6 dominates cost/accuracy/F1 in every
    %   eligible set regardless of the flag), but a future catalog could
    %   make D_perf/D_cpu genuinely vary with it -- a deliberate choice.
    tier_counts    = [sum(topo.level==1), sum(topo.level==2), sum(topo.level==3), sum(topo.level==4)];  % [NonRT,NearRT,CU,DU]
    tier_max_cost = zeros(1,4);
    tier_max_acc  = zeros(1,4);
    tier_max_f1   = zeros(1,4);
    for t = 1:4
        tier_eligible = any(any(sec_coverage_avail(:,:,topo.level==t), 3), 2);  % M×1 -- can cover ANY node of tier t, from ANY host
        tier_max_cost(t) = max(cpu_consump_values(tier_eligible));
        tier_max_acc(t)  = max(accuracy_values(tier_eligible));
        tier_max_f1(t)   = max(f1_score_values(tier_eligible));
    end
    tier_init_cost = init_cpu_range;   % already [NonRT,NearRT,CU,DU]-ordered; a per-tier node property, not model-eligibility-dependent

    D_perf = abs(accuracy_sign)*accuracy_perf_weight * sum(tier_counts.*tier_max_acc) + ...
             abs(f1_score_sign)   * f1_perf_weight    * sum(tier_counts.*tier_max_f1);

    % CPU: β-scaled cost (Eq.17) means the worst case is bounded by how much β
    % mass exists at all — exactly N units (Σ_covered Σ_{host,m} β=1 per
    % covered node), not by per-host model-cap slots (Qsum), since a single
    % host can now be assigned to cover up to N nodes. Activation term uses
    % each tier's own real max init cost (tier_init_cost above), the same
    % tier-aware bound the base cost term uses, rather than N times a
    % catalog-wide max -- so the denominator doesn't confound with whatever
    % variable a given experiment sweeps (e.g. active-node count).
    D_cpu = sum(tier_counts.*tier_max_cost) + sum(tier_counts.*tier_init_cost);
    
    
    % 2) Base weight derivation (fractions must sum to 1)
    req_w_frac = 1 - cpu_w_frac - perf_w_frac;   % should be ≥ 0
    assert(req_w_frac >= -1e-12, ...
        'req_w_frac (%.4e) went negative — check inputs.', req_w_frac);
    if req_w_frac < 0, req_w_frac = 0; end
    
    % Optional tiny renormalization (handles FP drift only)
    s = req_w_frac + perf_w_frac + cpu_w_frac;
    if abs(s - 1) > 1e-12
        req_w_frac  = req_w_frac  / s;
        perf_w_frac = perf_w_frac / s;
        cpu_w_frac  = cpu_w_frac  / s;
    end
    
    % Base weights (sum to base_weight_budget)
    weight_1 = base_weight_budget * req_w_frac;   % Requests
    weight_2 = base_weight_budget * perf_w_frac;  % Performance
    weight_3 = base_weight_budget * cpu_w_frac;   % CPU penalty
    base_weights = [weight_1, weight_2, weight_3];
    
    
    % 3) Record normalized weights for analysis
    normalized_base_weights = [req_w_frac, perf_w_frac, cpu_w_frac];
    
    
    % 4) Calculate objective weights  (ZERO-AWARE guards; no eps here)
    % Requests
    if D_req > 0 && weight_1 > 0
        w_req = weight_1 / D_req;
    else
        w_req = 0;
    end
    
    % Performance (e.g., if both perf weights are 0 → D_perf may be 0)
    if D_perf > 0 && weight_2 > 0
        w_perf = weight_2 / D_perf;
    else
        w_perf = 0;
    end
    
    % CPU
    if D_cpu > 0 && weight_3 > 0
        w_cpu = weight_3 / D_cpu;
    else
        w_cpu = 0;
    end
    
    objective_weights = [w_req; w_perf; w_cpu];
    
    
    
    % Checks
    if any(~isfinite(objective_weights))
        error('Objective weights are non-finite. Check denominators and base weights.');
    end
    if any(objective_weights < 0) || any(objective_weights > 1e+4)
        warning('Objective weights are outside [0, 1e+4]. Consider re-scaling.');
    end
    
    %% prechecks
    
    
    % ---------- Shapes ----------
    K_kpi   = size(kpi_need,2);
    M_local = size(kpi_need,1);
    assert(all(size(data_rate_values) == [M_local K_kpi]), 'data_rate_values must be M×K');
    
    % ---------- DU-related KPI id sets ----------
    idx   = registry.idx;
    getIds = @(g) getfield_or_empty(idx,g);

    ids_du_e2 = getIds('DU_E2');

    % ---------- Node sets ----------
    du_nodes = find(topo.level == 4);


    % ---------- Source marking sanity ----------
    % DU_E2 KPIs must have at least one DU source
    if ~isempty(ids_du_e2) && ~isempty(du_nodes)
        assert(sum(omega(ids_du_e2, du_nodes), 'all') > 0, ...
            'omega does not mark DU nodes as sources for DU_E2 KPIs.');
    end
    
    
    % ---------- F1 must exist (CU<->DU) ----------
    assert(any(topo.sigma(:,:,4,:,:), 'all'), 'No F1 entries in sigma');
    
    
    %% 10) Solve MILP
    
    
    %%%% Important - lambda_accuracy and lambda_f1 should be between 0 and 1 %%%%
    %%%% Means accuary and f1 values shoule be normalized between 0 and 1 %%%%%
    
    % Baseline restriction applies to the solve only; everything computed above
    % (normalization, requests, coverage counts) used the unmasked tensor.
    sec_for_solve = baseline_mask(sec_coverage_avail, topo, baseline_method);
    fprintf("Baseline method: %s\n", baseline_method);
    fprintf("Starting to build & solve MILP…\n");
    t_solve = tic;
    
    if any(strcmp(baseline_method, heuristic_methods))
        % Solver-free method: the inputs of solve_milp, the same sol layout back.
        % It gets the unrestricted tensor and prunes its own options.
        sol = baseline_heuristic(baseline_method, rngSeed, ...
                topo, org, requests, ...
                data_rate_values, omega, kpi_need, ...
                accuracy_sign, f1_score_sign, ...
                accuracy_perf_weight, f1_perf_weight, ...
                accuracy_values, f1_score_values, ...
                latency_values, cpu_consump_values, ...
                sec_for_solve, active_nodes, max_models_per_node, objective_weights, ...
                omega_avail, kpi_ifc_mask);
    else
        sol = solve_milp_highspy( ...
                topo, org, requests, ...
                data_rate_values, omega, kpi_need, ...
                accuracy_sign, f1_score_sign, ...   
                accuracy_perf_weight , f1_perf_weight , ... 
                accuracy_values, f1_score_values, ...
                latency_values, cpu_consump_values, ...
                sec_for_solve, active_nodes, max_models_per_node, objective_weights, ...        
                omega_avail, kpi_ifc_mask, solver_python);
    end
    % Solver columns of every row (the solver-free methods return no solver fields). The version
    % reads "HiGHS-1.12.0": readtable takes a bare "1.12.0" for a date, and a space in every row of
    % a file for the delimiter.
    if isfield(sol, 'solver')
        solver_name = string(sol.solver);
        solver_version = "HiGHS-" + string(sol.solver_version);
    else
        solver_name = "none";
        solver_version = "none";
    end
    
    solve_duration = toc(t_solve);
    fprintf("\n%s placement returned in %.4f s (Objective = %.4f, exitflag = %d)\n", ...
        baseline_method, solve_duration, sol.fval, sol.exitflag);
    disp(newline);


    if sol.exitflag <= 0
        % No feasible point (a restricted problem can have none), or the solver
        % failed. Log identifiers and solver status in a separate file, so the
        % main result CSV keeps one schema, and stop here.
        run_summary = struct( ...
            'RNGSeed',            rngSeed, ...
            'BaselineMethod',     baseline_method, ...
            'BWSet',              string(bw_set), ...
            'DetectConfigPolicy', detect_config_policy, ...
            'DUkpitoCU',          du_kpi_at_cu, ...
            'PerfWeightFrac',     perf_w_frac, ...
            'CPUWeightFrac',      cpu_w_frac, ...
            'ReqWeightFrac',      req_w_frac, ...
            'ExitFlag',           sol.exitflag, ...
            'Solver',             solver_name, ...
            'SolverVersion',      solver_version, ...
            'SolverRunTime',      solve_duration);
        log_file_inf = sprintf('result_bw_highspy_%s_perf_%.2f_cpu_%.2f_req_%.2f%s_infeasible.csv', ...
                       baseline_method, perf_w_frac, cpu_w_frac, req_w_frac, bw_tag);
        assert_same_header(log_file_inf, struct2table(run_summary));
        safe_append_table_csv(log_file_inf, struct2table(run_summary), 'Verify', false);
        return
    end

    if ~strcmp(baseline_method, 'ssorch')
        % alpha = X*sec for any solve_milp solution (its linkage rows force it).
        % Rebuild it from the UNMASKED tensor so check_feasibility below tests
        % the solution against the full SSOrch formulation.
        sol.alpha = double(double(sol.X_bin > 0.5) .* sec_coverage_avail);
    end
    
    
    %     sol.X_bin             – M×N binary matrix indicating model placements (1 if model m is placed at node n)
    %     sol.y_bin             – R×1 binary vector indicating which requests are satisfied
    %     sol.z_bin             - N×1 binary vector indicating whther orchestrator activates an otherwise inactive host
    %     sol.alpha             – M×N×N binary tensor α(m,host,covered) linking placements to coverage
    %     sol.beta              – M×N×N binary tensor β selecting the one α for each node
    %     sol.lambda_accuracy   – N×1 continuous vector of chosen accuracy levels per node
    %     sol.lambda_f1         – N×1 continuous vector of chosen F1‐score levels per node
    %     sol.selected_latency  – N×1 continuous vector of selected detection latency per node
    %     sol.fval              – scalar optimal objective value (maximized reward minus penalties)
    %     sol.exitflag          – integer exit flag from intlinprog (positive if solved to optimality)
    %     sol.solve_time        – scalar elapsed time (in seconds) for the solver call
    %     sol.relativegap       – intlinprog's reported optimality gap (NaN if no feasible point found)
    %     sol.dims              – struct of problem-size diagnostics (nVar, nRowsA, nRowsAeq, M, N, R, J, D)
    %     sol.slacks            – vector of constraint slacks (b – A*v) for binding analysis
    %     sol.binding_rows      – indices of constraints that are tight at optimality
    %     sol.binding           – struct grouping binding_rows by constraint block (cover, perf, etc.)
    
    
    
    %% 11) Check feasibility
    
    % ---- objective_term_values (λ-based) ----
    objective_term_values = zeros(3,1);
    objective_term_values(1) = sol.y_bin' * requests.value;
    
    % Node-level performance via lambdas (include signs & per-metric weights)
    objective_term_values(2) = ...
        accuracy_perf_weight * accuracy_sign   * sum(sol.lambda_accuracy) + ...
        f1_perf_weight       * f1_score_sign   * sum(sol.lambda_f1);
    
    % CPU penalty term (Eq.17/Eq.24a — β-scaled: cost tracks assigned coverage)
    z = sol.z_bin(:).';
    cpu_base = reshape(sum(sum(sol.beta .* cpu_consump_values(:), 1), 3), 1, N);  % 1×N, Σ_m Σ_covered cpu(m)*β(m,host,covered)
    cpu_init = (topo.init_cpu_values(:).') .* (1 - active_nodes(:).') .* z;
    objective_term_values(3) = sum(cpu_base + cpu_init);
    
    
    % ---- weights (already normalized as above) ----
    weighted_objective_terms = zeros(3,1);
    weighted_objective_terms(1) = objective_weights(1) * objective_term_values(1);
    weighted_objective_terms(2) = objective_weights(2) * objective_term_values(2);
    weighted_objective_terms(3) = objective_weights(3) * objective_term_values(3);
    
    opt_val_after_mapping = weighted_objective_terms(1) ...
                          + weighted_objective_terms(2) ...
                          - weighted_objective_terms(3);
    
    
    
    % Normalized objective-term breakdown (each in ~[0,1], barring FP drift)
    normalized_objective_terms = zeros(3,1);
    
    % 1) Requests
    if D_req <= 0
        normalized_objective_terms(1) = 0;
    else
        normalized_objective_terms(1) = objective_term_values(1) / D_req;
    end
    
    % 2) Performance (uses instance-aware achievable D_perf)
    if D_perf <= 0
        normalized_objective_terms(2) = 0;
    else
        normalized_objective_terms(2) = objective_term_values(2) / D_perf;
    end
    
    % 3) CPU (cost fraction)
    if D_cpu <= 0
        normalized_objective_terms(3) = 0;
    else
        normalized_objective_terms(3) = objective_term_values(3) / D_cpu;
    end
    
    
    disp(newline)
    fprintf("Base weights for the objective: [%.4f  %.4f  %.4f]\n", base_weights);
    fprintf("Objective weights:               [%.5f  %.5f  %.5f]\n", objective_weights);
    fprintf("Normalized base weights:         [%.4f  %.4f  %.4f]\n", normalized_base_weights);
    fprintf("Objective terms:                 [%.4f  %.4f  %.4f]\n", objective_term_values);
    fprintf("Normalized objective:            [%.4f  %.4f  %.4f]\n", normalized_objective_terms);
    fprintf("Weighted Objective:              [%.4f  %.4f  %.4f]\n", weighted_objective_terms);
    disp(newline)
    
    if abs(opt_val_after_mapping - sol.fval) > 1e-8
        warning('Objective mismatch: mapped=%.12g, solver=%.12g', opt_val_after_mapping, sol.fval);
    end
    
    
    is_feasible = isstruct(sol) && isfield(sol,'exitflag') && sol.exitflag > 0;
    
    [feas, vio] = check_feasibility( ...
                    topo, org, requests, sol, ...
                    data_rate_values, omega, kpi_need, ...
                    accuracy_sign, f1_score_sign, ...   
                    accuracy_values, f1_score_values, ...
                    latency_values, cpu_consump_values, ...
                    sec_coverage_avail, active_nodes, ...
                    max_models_per_node, ...
                    omega_avail, kpi_ifc_mask);
    
    
    %% 12) Save the data
    
    tol = 1e-7;
    
    % Local dims (defensive; cheap & avoids shape bugs)
    N = topo.N;
    J = size(topo.bw_threshold, 3);
    M = size(sol.X_bin, 1);
    R = numel(sol.y_bin);
    D = size(omega, 2);
    
    % --------------------------- CPU utilization --------------------------- %
    % Eq.17: CPU = Σ_m Σ_covered cpu(m)*β(m,host,covered) + init_cpu(host)*(1-active(host))*z(host)
    z = sol.z_bin(:).';                % 1×N

    cpu_base = reshape(sum(sum(sol.beta .* cpu_consump_values(:), 1), 3), 1, N);  % 1×N
    cpu_init = (topo.init_cpu_values(:).') .* (1 - active_nodes(:).') .* z;  % 1×N
    cpu_used = cpu_base + cpu_init;                                % 1×N
    
    cpu_cap  = topo.cpu_threshold';
    cpu_cap(cpu_cap<=0) = NaN;
    cpu_util = cpu_used ./ cpu_cap;
    
    cpu_util_finite = cpu_util(isfinite(cpu_util));
    if isempty(cpu_util_finite)
        max_cpu_util = 0; avg_cpu_util = 0;
    else
        max_cpu_util = max(cpu_util_finite);
        avg_cpu_util = mean(cpu_util_finite);
    end
    
    % Headroom (slack)
    cpu_slack = max(0, cpu_cap - cpu_used);
    cpu_slack_finite = cpu_slack(isfinite(cpu_slack));
    if isempty(cpu_slack_finite)
        cpu_head_min = 0; cpu_head_mean = 0; cpu_head_p50 = 0; cpu_head_p95 = 0;
    else
        cpu_head_min  = min(cpu_slack_finite);
        cpu_head_mean = mean(cpu_slack_finite);
        cpu_head_p50  = prctile(cpu_slack_finite,50);
        cpu_head_p95  = prctile(cpu_slack_finite,95);
    end
    
    % -------- NEW: CPU per-tier (Used and Utilization) --------
    % We summarize both, since "used" shows absolute load and "utilization" normalizes by capacity.
    lvl = topo.level(:)';                               % 1..4
    tierName = ["NonRTRIC","NearRTRIC","CU","DU"];      % stable labels
    cpu_used_tier = zeros(1,4);
    cpu_util_tier = zeros(1,4);
    for t = 1:4
        mask = (lvl==t);
        used_sum = sum(cpu_used(mask), 'omitnan');      % absolute load
        cap_sum  = sum(cpu_cap(mask),  'omitnan');      % effective capacity (NaNs ignored)
        cpu_used_tier(t) = used_sum;
        if cap_sum > 0
            cpu_util_tier(t) = used_sum / cap_sum;      % normalized usage
        else
            cpu_util_tier(t) = 0;
        end
    end
    
    
    
    % ------------------------- Bandwidth utilization ----------------------- %
    % Mirror the solver/checker exactly (Eq.18′ — β-scaled, charges only the
    % actually assigned provider, not merely eligible-but-unassigned hosts):
    %   T(m,d,host) = [ ( (data_rate .* kpi_need) ⊙ mask_j ) * omega ](m,d) * [sigma(nd,ndd,j) ⊙ omega_avail](d,host)
    %   usage(nd→ndd, j) = sum_{m,d,host} T(m,d,host) * beta(m,host,d)
    %
    % Shapes (for reference):
    %   data_rate_values : M×K
    %   kpi_need         : M×K
    %   kpi_ifc_mask     : K×J (logical)
    %   omega            : K×D
    %   omega_avail      : D×N (logical)
    %   sigma            : N×N×J×D×N

    MK = (data_rate_values .* double(kpi_need));   % M×K (host-independent pull)
    betaP = permute(sol.beta, [1,3,2]);            % (m,covered=d,host) — matches T's (M,D,N) axes below

    bw_util  = zeros(N,N,J);
    bw_usage = zeros(N,N,J);

    % Per-host bandwidth DEMAND GENERATED (distinct from bw_usage/bw_util
    % above, which stay correctly per-LINK): a host's assigned coverage
    % reaches it over several links, one per covered node (each node sends
    % its own KPMs to the host in one hop), so there is no single
    % link whose usage "belongs to" one host -- attributing capacity/usage
    % to a host would be arbitrary. Demand generated sidesteps that: for
    % each host, accumulate Σ_m Σ_d T(m,d,host)*β(m,host,d) across every
    % link this host's own assigned coverage touches, mirroring how CPU
    % cost is already attributed to the consuming host. Link-level
    % accounting (bw_usage/bw_util/the constraint itself) is unchanged.
    host_bw_generated = zeros(1,N);

    for nd = 1:N
      for ndd = 1:N
        for j = 1:J
          cap = topo.bw_threshold(nd,ndd,j);
          if cap > 0 && any(topo.sigma(nd,ndd,j,:,:), 'all')
              % Per-interface KPI filter (row-broadcast over M)
              mask_j = double(kpi_ifc_mask(:, j)).';   % 1×K
              if ~any(mask_j)
                  % Nothing rides this interface → zero load on all links of type j
                  bw_usage(nd,ndd,j) = 0;
                  bw_util (nd,ndd,j) = 0;
                  continue;
              end

              MK_j = MK .* mask_j;         % M×K (zeros KPIs not allowed on interface j)
              B_j  = MK_j * omega;         % M×D per-model pull from each source for interface j

              % Effective path slice for this link/interface: D×N (sources→hosts)
              sig = reshape(topo.sigma(nd,ndd,j,:,:), [D, N]);
              sig_eff = logical(sig) & logical(omega_avail);   % policy/availability gated

              if any(sig_eff, 'all')
                  % Attribute traffic to the actually-assigned provider β(m,host,d)
                  T = B_j .* reshape(sig_eff, [1, D, N]);   % (m,d,host)
                  TB = T .* betaP;                          % (m,d,host)
                  usage = sum(TB(:));
                  % Accumulate this link's contribution into whichever
                  % host(s) it's attributable to (dim 3 = host).
                  host_bw_generated = host_bw_generated + reshape(sum(sum(TB,1),2), 1, N);
              else
                  usage = 0;
              end

              bw_usage(nd,ndd,j) = usage;
              bw_util (nd,ndd,j) = usage / cap;
          else
              bw_usage(nd,ndd,j) = 0;
              bw_util (nd,ndd,j) = 0;
          end
        end
      end
    end
    
    
    % Only consider links with positive capacity AND at least one σ path
    cap_pos_mask = topo.bw_threshold > 0;  % keep as you had
    path_mask    = squeeze(any(any(topo.sigma,4),5));  % N×N×J: true if any (d→n) path exists for (nd,ndd,j)
    eff_mask     = cap_pos_mask & path_mask;
    
    bw_vals  = bw_util(eff_mask);
    bw_slack = topo.bw_threshold(eff_mask) - bw_usage(eff_mask);
    bw_slack = bw_slack(isfinite(bw_slack));
    
    if isempty(bw_vals)
        max_bw_util = 0;  avg_bw_util = 0;
    else
        max_bw_util = max(bw_vals);
        avg_bw_util = mean(bw_vals);
    end
    
    if isempty(bw_slack)
        bw_head_min = 0;  bw_head_mean = 0; bw_head_p50 = 0; bw_head_p95 = 0;
    else
        bw_head_min  = min(bw_slack);
        bw_head_mean = mean(bw_slack);
        bw_head_p50  = prctile(bw_slack,50);
        bw_head_p95  = prctile(bw_slack,95);
    end

    % Per-host bandwidth demand generated (reporting-only; see the note at
    % host_bw_generated's initialization above -- this is demand a host's
    % own deployments generate, summed across every link it touches, not an
    % attribution of any one link's capacity/usage to that host).
    max_bw_demand_generated = max(host_bw_generated);
    avg_bw_demand_generated = mean(host_bw_generated);
    bw_demand_generated_tier = zeros(1,4);
    for t = 1:4
        bw_demand_generated_tier(t) = sum(host_bw_generated(lvl==t));
    end



    % ---------------------- Other high-level metrics ----------------------- %
    num_active_nodes_before  = sum(active_nodes);
    num_requests_mapped      = sum(sol.y_bin);
    model_hosting_nodes      = sum( any(sol.X_bin,1) );
    total_model_deployments  = nnz(sol.X_bin);
    total_nodes_activate_by_orch = nnz(sol.z_bin);
    
    % Robust priority flags (present → use; else treat all as "low")
    if isfield(requests,'is_high') && ~isempty(requests.is_high) ...
       && numel(requests.is_high)==numel(sol.y_bin)
        priority_high = requests.is_high(:);
        priority_low  = ~requests.is_high(:);
    else
        priority_high = false(numel(sol.y_bin),1);
        priority_low  = true(numel(sol.y_bin),1);
    end
    num_high = sum(priority_high);
    num_low  = sum(priority_low);
    
    coverCounts = squeeze(sum(sol.alpha, [1 2]));   % N×1
    num_violations = numel(vio);                    % from your checker
    
    denom = sum(sol.X_bin(:));
    if denom > 0
        % avg latency across (m,host) that are actually deployed
        avg_latency = sum(sum(sol.X_bin .* latency_values)) / denom;
    else
        avg_latency = 0;   % no deployments → define as 0
    end
    
    if R > 0
        request_fulfillment_rate = num_requests_mapped / R;
    else
        request_fulfillment_rate = 0;   % avoid NaN when R=0
    end
    
    high_priority_fulfilled        = sum(sol.y_bin(priority_high));
    low_priority_fulfilled         = sum(sol.y_bin(priority_low));
    high_priority_fulfillment_rate = high_priority_fulfilled / max(num_high, 1);
    low_priority_fulfillment_rate  = low_priority_fulfilled  / max(num_low,  1);
    
    
    
    % ------------------------- Satisfaction rates -------------------------- %
    % Denied-side rates: among UNFULFILLED requests, how many already meet
    % their own threshold on each axis at the nodes they targeted (denial
    % came from something other than that axis) vs. how many don't (the
    % axis itself wasn't met anywhere) -- see calculate_satisfaction_rates.m's
    % own header for why the fulfilled-side version of this check is a
    % tautology (always 1.0, forced by the solver's own constraints) and was
    % replaced by this instead.
    [unfulfilled_meets_latency_rate, unfulfilled_meets_accuracy_rate, ...
     unfulfilled_meets_f1_rate, unfulfilled_scoped_count] = ...
        calculate_satisfaction_rates(sol, requests, accuracy_sign, f1_score_sign);
    
    
    
    % --------------- NEW: Security headroom & latency per-tier -------------- %
    % Headroom: signed so "higher is safer" regardless of maximize/minimize.
    lamAcc = sol.lambda_accuracy(:);   % N×1
    lamF1  = sol.lambda_f1(:);         % N×1
    orgAcc = org.accuracy_threshold(:);
    orgF1  = org.f1_threshold(:);
    
    if R > 0
        Y = sol.y_bin(:);                          % R×1
        acc_req = requests.acc_threshold;          % R×N
        f1_req  = requests.f1_threshold;           % R×N
        orgAccRow = orgAcc.'; orgF1Row = orgF1.';
    
        thrA_mat = bsxfun(@times, Y, acc_req) + bsxfun(@times, (1 - Y), repmat(orgAccRow, R, 1)); % R×N
        thrF_mat = bsxfun(@times, Y, f1_req ) + bsxfun(@times, (1 - Y), repmat(orgF1Row, R, 1));  % R×N
    
        if accuracy_sign >= 0
            thrA_eff = max(thrA_mat, [], 1).';
        else
            thrA_eff = min(thrA_mat, [], 1).';
        end
        if f1_score_sign >= 0
            thrF_eff = max(thrF_mat, [], 1).';
        else
            thrF_eff = min(thrF_mat, [], 1).';
        end
    else
        % No requests: fall back to organizational thresholds
        thrA_eff = orgAcc;
        thrF_eff = orgF1;
    end
    
    acc_headroom_signed = accuracy_sign   .* (lamAcc - thrA_eff);   % N×1
    f1_headroom_signed  = f1_score_sign   .* (lamF1  - thrF_eff);   % N×1
    selLat              = sol.selected_latency(:);                  % N×1
    
    % Preallocate arrays (store first; record later to run_summary)
    acc_head_min_tier = zeros(1,4);
    acc_head_p50_tier = zeros(1,4);
    acc_head_p95_tier = zeros(1,4);
    f1_head_min_tier  = zeros(1,4);
    f1_head_p50_tier  = zeros(1,4);
    f1_head_p95_tier  = zeros(1,4);
    lat_p50_tier      = zeros(1,4);
    lat_p95_tier      = zeros(1,4);
    lat_max_tier      = zeros(1,4);
    
    % Per-tier summaries: Acc/F1 headroom → {Min, P50, P95}; Latency → {P50, P95, Max}
    for t = 1:4
        maskN = (lvl==t);           % group by covered node tier
        % Accuracy headroom
        vA = acc_headroom_signed(maskN);
        if isempty(vA), a_min=0; a_p50=0; a_p95=0; else
            a_min = min(vA); a_p50 = prctile(vA,50); a_p95 = prctile(vA,95);
        end
        acc_head_min_tier(t) = a_min;
        acc_head_p50_tier(t) = a_p50;
        acc_head_p95_tier(t) = a_p95;
    
        % F1 headroom
        vF = f1_headroom_signed(maskN);
        if isempty(vF), f_min=0; f_p50=0; f_p95=0; else
            f_min = min(vF); f_p50 = prctile(vF,50); f_p95 = prctile(vF,95);
        end
        f1_head_min_tier(t) = f_min;
        f1_head_p50_tier(t) = f_p50;
        f1_head_p95_tier(t) = f_p95;
    
        % Latency distribution
        vL = selLat(maskN);
        if isempty(vL), l_p50=0; l_p95=0; l_max=0; else
            l_p50 = prctile(vL,50); l_p95 = prctile(vL,95); l_max = max(vL);
        end
        lat_p50_tier(t) = l_p50;
        lat_p95_tier(t) = l_p95;
        lat_max_tier(t) = l_max;
    end
    
    
    % ========================== Scope related metrics ====================== %
    % ----- helpers -----
    H = build_hierarchy_index(topo);
    
    % ----- 1) Scoping meta (locals) -----
    rs_ScopePreset = "";
    if isfield(scope_config,'meta') && isfield(scope_config.meta,'name')
        rs_ScopePreset = string(scope_config.meta.name);
    end
    if isfield(scope_config,'mode_policy')
        rs_ScopePolicy = string(scope_config.mode_policy);
    elseif isfield(requests,'scope_policy') && ~isempty(requests.scope_policy)
        rs_ScopePolicy = string(requests.scope_policy(1));
    else
        rs_ScopePolicy = "";
    end
    if isfield(scope_config,'global_mode')
        rs_ScopeGlobalMode = string(scope_config.global_mode);
    elseif isfield(requests,'scope_global_mode') && ~isempty(requests.scope_global_mode)
        rs_ScopeGlobalMode = string(requests.scope_global_mode(1));
    else
        rs_ScopeGlobalMode = "";
    end
    
    % Multi-subtree knobs (for audit trails)
    ms_K    = NaN; ms_root = ""; ms_dedup = "";
    if isfield(scope_config,'multi_subtree') && isstruct(scope_config.multi_subtree)
        ms = scope_config.multi_subtree;
        if isfield(ms,'K') && ~isempty(ms.K),                   ms_K    = double(ms.K);          end
        if isfield(ms,'root_level') && ~isempty(ms.root_level), ms_root = string(ms.root_level); end
        if isfield(ms,'dedup') && ~isempty(ms.dedup),           ms_dedup = string(ms.dedup);     end
    end
    
    % ----- 2) Scope shape metrics (locals) -----
    if isfield(requests,'lat_threshold')
        R_local = size(requests.lat_threshold,1);
    else
        R_local = 0;
    end
    if isfield(requests,'scoped_nodes') && ~isempty(requests.scoped_nodes)
        scope_sizes = cellfun(@numel, requests.scoped_nodes);
    else
        scope_sizes = [];
    end
    rs_AvgScopeSize = mean0(scope_sizes);
    
    % Count scopes by mode
    if isfield(requests,'scope_mode')
        modes_raw = lower(string(requests.scope_mode));
    else
        modes_raw = strings(0,1);
    end
    mode_keys   = ["subtree","multi_subtree","sparse","whole_topology"];
    mode_counts = zeros(1, numel(mode_keys));
    for i=1:numel(mode_keys)
        mode_counts(i) = sum(modes_raw == mode_keys(i));
    end
    
    % Count nodes per level within each scope + domains touched
    scope_nr_cnt      = zeros(R_local,1);
    scope_cu_cnt      = zeros(R_local,1);
    scope_du_cnt      = zeros(R_local,1);
    domains_per_req   = zeros(R_local,1);
    all_domains_union = [];
    
    for r = 1:R_local
        nodes_r = requests.scoped_nodes{r};
        if isempty(nodes_r), continue; end
        lv = topo.level(nodes_r);
        scope_nr_cnt(r) = sum(lv==2);
        scope_cu_cnt(r) = sum(lv==3);
        scope_du_cnt(r) = sum(lv==4);
    
        nr_nodes = nodes_r(lv==2);
        cu_nodes = nodes_r(lv==3);
        du_nodes = nodes_r(lv==4);
        dom_r = unique([nr_nodes, H.nr_of_cu(cu_nodes), H.nr_of_du(du_nodes)]);
        dom_r(dom_r==0) = [];
        domains_per_req(r) = numel(dom_r);
        all_domains_union  = unique([all_domains_union, dom_r]);
    end
    
    rs_AvgScopeNR       = mean0(scope_nr_cnt);
    rs_AvgScopeCU       = mean0(scope_cu_cnt);
    rs_AvgScopeDU       = mean0(scope_du_cnt);
    rs_DomainsTouched   = numel(all_domains_union);
    rs_AvgDomainsPerReq = mean0(domains_per_req);
    
    % ----- 3) By-profile & by-mode fulfillment (locals) -----
    pnames = string({req_profiles.name});
    P = numel(pnames);
    
    % Column-safe inputs
    if isfield(requests,'profile_index')
        prof_idx = requests.profile_index(:);
    else
        prof_idx = zeros(0,1);
    end
    ybin = sol.y_bin(:);          % R×1
    
    % Totals per profile & served per profile (all requests)
    counts_by_id = accumarray_safe(prof_idx, 1,   [P 1]);
    served_by_id = accumarray_safe(prof_idx, ybin,[P 1]);
    
    % High-priority totals / served per profile
    if isfield(requests,'is_high') && ~isempty(requests.is_high)
        mask = requests.is_high(:);
        hp_total  = accumarray_safe(prof_idx(mask), ones(nnz(mask),1), [P 1]);
        hp_served = accumarray_safe(prof_idx(mask), ybin(mask),        [P 1]);
    else
        hp_total  = zeros(P,1);
        hp_served = zeros(P,1);
    end
    % rates (0 when a profile has no highs)
    hp_rate = zeros(P,1);
    nz = hp_total > 0;
    hp_rate(nz) = hp_served(nz) ./ max(hp_total(nz),1);     % guard
    
    % Served by mode (counts)
    served_by_mode = zeros(1, numel(mode_keys));
    for k = 1:numel(mode_keys)
        mk = (modes_raw == mode_keys(k));
        served_by_mode(k) = sum(ybin(mk));
    end
    
    % ----------------------- Must-add #1: rates (not just counts) ---------- %
    served_rate_by_mode = zeros(1,numel(mode_keys));
    for k = 1:numel(mode_keys)
        served_rate_by_mode(k) = safe_div(served_by_mode(k), mode_counts(k));
    end
    served_rate_by_profile = zeros(P,1);
    for i = 1:P
        served_rate_by_profile(i) = safe_div(served_by_id(i), counts_by_id(i));
    end
    
    % ----------------------- Must-add #3: fairness (Gini) ------------------ %
    dep_per_node = sum(sol.X_bin, 1);  % 1×N (deployments per node)
    gini_cpu  = gini_index(cpu_util_finite);      % fairness of CPU utilization (over finite)
    gini_deps = gini_index(dep_per_node(:));      % fairness of deployments per node
    
    % =================== ====== FINAL: append everything to run_summary =================== %
    
    run_summary.Timestamp              = datetime('now','TimeZone','UTC','Format','yyyy-MM-dd HH:mm:ss.SSS');
    run_summary.RNGSeed                = rngSeed;
    run_summary.NumNearRT              = num_nearRT;
    run_summary.NumCU                  = num_cu;
    run_summary.NumDU                  = num_du;
    run_summary.TotalNodes             = topo.N;
    run_summary.TotalModels            = M;
    run_summary.TotalRequests          = R;
    run_summary.CapacityPreset         = cap_preset;
    run_summary.BWSet                  = string(bw_set);    % link caps actually used (the preset's, or a bandwidth set's)
    run_summary.BWCap_E2               = e2_nearRT_cu;
    run_summary.BWCap_F1               = f1_cu_du;
    run_summary.BWCap_O1               = o1_nonRT_cu;
    run_summary.BWCap_A1               = a1_nonRT_nearRT;
    run_summary.MaxModelPerNode        = max(max_models_per_node);
    
    run_summary.DeactFrac              = deact_node_frac;
    run_summary.DeactMode              = deact_mode;
    run_summary.DeactLevels            = join(string(considered_deact_levels), ',');
    run_summary.ActiveNodesBefore      = num_active_nodes_before;

    run_summary.DeactFracActual_Eligible = actual_deact_frac_eligible;   % realized over eligible tiers
    run_summary.ActualDeactNodeFrac    = actual_deact_frac_all;          % Actual deact frac
    
    % Priority configuration
    run_summary.PriorityMethod               = req_priorityConfig.method;
    run_summary.HighPriorityRequestedFrac    = high_prio_frac;         % input
    run_summary.HighPriorityActualFrac       = actual_high_prio_frac;  % realized (≈ input ± 1/R)
    
    % Coverage related parameters
    run_summary.DUkpitoCU              = du_kpi_at_cu;
    run_summary.DetectConfigPolicy     = detect_config_policy;
    run_summary.BaselineMethod         = baseline_method;
    run_summary.EligibleTriples          = nnz(sec_coverage_avail);   % decision space of the unrestricted problem
    run_summary.EligibleTriplesAfterMask = nnz(sec_for_solve);        % decision space this method searched
    run_summary.KpiConfigPolicy        = kpi_config_policy;
    run_summary.ADScenario             = string(ad_scenario);
    run_summary.TotalKPIRegistry       = registry.tot_kpis;
    
    % Scope meta
    run_summary.ScopePreset            = rs_ScopePreset;
    run_summary.ScopePolicy            = rs_ScopePolicy;
    run_summary.ScopeGlobalMode        = rs_ScopeGlobalMode;
    
    % Multi-subtree knobs
    run_summary.ScopeMultiSubtree_K    = ms_K;
    run_summary.ScopeMultiSubtree_root = ms_root;
    run_summary.ScopeMultiSubtree_dedup= ms_dedup;
    
    % Scope shape scalars
    run_summary.AvgScopeSize           = rs_AvgScopeSize;
    run_summary.AvgScopeCU             = rs_AvgScopeCU;
    run_summary.AvgScopeDU             = rs_AvgScopeDU;
    run_summary.AvgScopeNR             = rs_AvgScopeNR;
    run_summary.DomainsTouched         = rs_DomainsTouched;
    run_summary.AvgDomainsPerReq       = rs_AvgDomainsPerReq;
    
    
    
    % Fulfillment / priority
    run_summary.RequestsMapped                = num_requests_mapped;
    run_summary.RequestFulfillmentRate        = request_fulfillment_rate;
    run_summary.HighPriorityTotal             = num_high;
    run_summary.LowPriorityTotal              = num_low;
    run_summary.HighPriorityServed            = high_priority_fulfilled;
    run_summary.LowPriorityServed             = low_priority_fulfilled;
    run_summary.HighPriorityFulfillRate       = high_priority_fulfillment_rate;
    run_summary.LowPriorityFulfillRate        = low_priority_fulfillment_rate;
    
    % Model placement / coverage
    run_summary.ModelHostingNodes       = model_hosting_nodes;
    run_summary.TotalModelDeployments   = total_model_deployments;
    run_summary.TotalNodesActivated     = total_nodes_activate_by_orch;
    
    % Solver stats
    run_summary.AvgLambdaAccuracy       = mean(sol.lambda_accuracy);
    run_summary.MaxLambdaAccuracy       = max(sol.lambda_accuracy);
    run_summary.MinLambdaAccuracy       = min(sol.lambda_accuracy);
    run_summary.AvgLambdaF1             = mean(sol.lambda_f1);
    run_summary.MaxLambdaF1             = max(sol.lambda_f1);
    run_summary.MinLambdaF1             = min(sol.lambda_f1);
    run_summary.AvgSelectedLatency      = mean(sol.selected_latency);
    run_summary.MaxSelectedLatency      = max(sol.selected_latency);
    run_summary.MinSelectedLatency      = min(sol.selected_latency);
    run_summary.AvgCoverageRedundancy   = mean(coverCounts);
    run_summary.MaxCoverageRedundancy   = max(coverCounts);
    
    run_summary.Solver                  = solver_name;
    run_summary.SolverVersion           = solver_version;
    run_summary.SolverRunTime           = sol.solve_time;
    run_summary.AlgoRunTime             = solve_duration;
    run_summary.ExitFlag                = sol.exitflag;
    run_summary.RelativeGap             = sol.relativegap;
    run_summary.ObjectiveValue          = sol.fval;
    run_summary.MappedObjVal            = opt_val_after_mapping;
    run_summary.NumVars                 = sol.dims.nVar;
    run_summary.NumRowsA                = sol.dims.nRowsA;
    run_summary.NumRowsAeq              = sol.dims.nRowsAeq;

    % Diagnostics of the solver-free methods (baseline_heuristic.m): one Heur<Field> column per field.
    if isfield(sol, 'heur') && isstruct(sol.heur)
        hf = fieldnames(sol.heur);
        for i = 1:numel(hf), run_summary.("Heur" + hf{i}) = sol.heur.(hf{i}); end
    end

    % Per-section constraint-build timing breakdown (profiling; see
    % solve_milp.m's sol.timing/sol.timing_eq, §5/§6). Iterated via
    % fieldnames() rather than hardcoded so new sections there flow through
    % automatically without needing a matching edit here.
    if isfield(sol, 'timing') && isstruct(sol.timing)
        tf = fieldnames(sol.timing);
        for i = 1:numel(tf), run_summary.("Timing_" + tf{i}) = sol.timing.(tf{i}); end
    end
    if isfield(sol, 'timing_eq') && isstruct(sol.timing_eq)
        tf = fieldnames(sol.timing_eq);
        for i = 1:numel(tf), run_summary.("TimingEq_" + tf{i}) = sol.timing_eq.(tf{i}); end
    end
    
    run_summary.AvgLatency              = avg_latency;
    run_summary.IsFeasible              = feas;
    run_summary.NumViolations           = num_violations;
    
    run_summary.UnfulfilledMeetsLatencyRate  = unfulfilled_meets_latency_rate;
    run_summary.UnfulfilledMeetsAccuracyRate = unfulfilled_meets_accuracy_rate;
    run_summary.UnfulfilledMeetsF1Rate       = unfulfilled_meets_f1_rate;
    run_summary.UnfulfilledScopedCount       = unfulfilled_scoped_count;
    
    % CPU / BW utilization (max/avg)
    run_summary.MaxCPUUtil              = max_cpu_util;
    run_summary.AvgCPUUtil              = avg_cpu_util;
    run_summary.MaxBWUtil               = max_bw_util;
    run_summary.AvgBWUtil               = avg_bw_util;
    
    % Headroom (slack) summaries (Must-add #2)
    run_summary.CPUHeadroom_Min         = cpu_head_min;
    run_summary.CPUHeadroom_Mean        = cpu_head_mean;
    run_summary.CPUHeadroom_P50         = cpu_head_p50;
    run_summary.CPUHeadroom_P95         = cpu_head_p95;
    
    run_summary.BWHeadroom_Min          = bw_head_min;
    run_summary.BWHeadroom_Mean         = bw_head_mean;
    run_summary.BWHeadroom_P50          = bw_head_p50;
    run_summary.BWHeadroom_P95          = bw_head_p95;

    % Per-host bandwidth demand generated (see host_bw_generated's own note
    % above: demand a host's deployments generate across every link they
    % touch, not link capacity/usage attributed to a host -- that stays
    % correctly link-level in MaxBWUtil/AvgBWUtil/BWTotalUsage_* above).
    % Intended to sit alongside HostSelectionMax/Mean/Gini (coverage
    % fan-out) so a reader can correlate fan-out with bandwidth demand.
    run_summary.BWDemandGeneratedMax    = max_bw_demand_generated;
    run_summary.BWDemandGeneratedMean   = avg_bw_demand_generated;
    for t = 1:4
        run_summary.("BWDemandGenerated_" + tierName(t)) = bw_demand_generated_tier(t);
    end

    % NEW: Per-tier CPU used & utilization (compact and plottable)
    for t = 1:4
        run_summary.("CPUUsed_" + tierName(t)) = cpu_used_tier(t);
        run_summary.("CPUUtil_" + tierName(t)) = cpu_util_tier(t);
    end
    run_summary.CPUUsedTotal = sum(cpu_used_tier);   % total CPU units consumed over all nodes
    
    % NEW: Per-tier security headroom (Accuracy/F1) and latency distributions
    for t = 1:4
        run_summary.("AccHeadroom_Min_" + tierName(t)) = acc_head_min_tier(t);
        run_summary.("AccHeadroom_P50_" + tierName(t)) = acc_head_p50_tier(t);
        run_summary.("AccHeadroom_P95_" + tierName(t)) = acc_head_p95_tier(t);
    
        run_summary.("F1Headroom_Min_"  + tierName(t)) = f1_head_min_tier(t);
        run_summary.("F1Headroom_P50_"  + tierName(t)) = f1_head_p50_tier(t);
        run_summary.("F1Headroom_P95_"  + tierName(t)) = f1_head_p95_tier(t);
    
        run_summary.("Latency_P50_" + tierName(t)) = lat_p50_tier(t);
        run_summary.("Latency_P95_" + tierName(t)) = lat_p95_tier(t);
        run_summary.("Latency_Max_" + tierName(t)) = lat_max_tier(t);
    end
    
    % Weight vectors / objective breakdown (guard against missing vars)
    run_summary.ReqWeightFrac              = req_w_frac;
    run_summary.PerfWeightFrac             = perf_w_frac;
    run_summary.CPUWeightFrac              = cpu_w_frac;
    run_summary.BaseWeightBudget           = base_weight_budget;
    
    run_summary.D_req  = D_req;
    run_summary.D_perf = D_perf;
    run_summary.D_cpu  = D_cpu;
    
    if exist('base_weights','var'),              for i = 1:numel(base_weights),              run_summary.("BaseWeights_" + i) = base_weights(i);              end, end
    if exist('objective_weights','var'),         for i = 1:numel(objective_weights),         run_summary.("ObjectiveWeights_" + i) = objective_weights(i);     end, end
    if exist('normalized_base_weights','var'),   for i = 1:numel(normalized_base_weights),   run_summary.("NormalizedBaseWeights_" + i) = normalized_base_weights(i); end, end
    if exist('objective_term_values','var'),     for i = 1:numel(objective_term_values),     run_summary.("ObjTermValues_" + i) = objective_term_values(i);    end, end
    if exist('weighted_objective_terms','var'),  for i = 1:numel(weighted_objective_terms),  run_summary.("WeightedObjTerms_" + i) = weighted_objective_terms(i); end, end
    if exist('normalized_objective_terms','var'),for i = 1:numel(normalized_objective_terms), run_summary.("NormalizedObjTerms_" + i) = normalized_objective_terms(i); end, end
    
    
    
    % --- Per-level model deployments (placements) ---
    lvl = topo.level(:)';  % 1=Non-RT, 2=Near-RT, 3=CU, 4=DU
    
    deploy_nonrt  = nnz(sol.X_bin(:, lvl==1));
    deploy_nearrt = nnz(sol.X_bin(:, lvl==2));
    deploy_cu     = nnz(sol.X_bin(:, lvl==3));
    deploy_du     = nnz(sol.X_bin(:, lvl==4));
    
    % Add to run_summary with requested suffixes
    deploy_baseName = "ModelDeploymentsPerLevel";
    run_summary.(deploy_baseName + "_CU")         = deploy_cu;
    run_summary.(deploy_baseName + "_DU")         = deploy_du;
    run_summary.(deploy_baseName + "_NearRTRIC")  = deploy_nearrt;
    run_summary.(deploy_baseName + "_NonRTRIC")   = deploy_nonrt;


    % Per level node activation
    tierName = ["NonRTRIC","NearRTRIC","CU","DU"];
    for t = 1:4
        run_summary.("NodesActivated_" + tierName(t)) = sum(sol.z_bin(:) & (topo.level(:)==t));
    end

    
    % --- hosts-with-inputs rates overall and per tier ---
    % has_input is M×host×covered; a host "has inputs" if any model has a
    % genuine per-covered-node input at it for at least one covered node.
    hosts_with_inputs_any = squeeze(any(any(has_input,1),3))';   % 1×N
    lvl = topo.level(:)';                           % 1..4
    tierName = ["NonRTRIC","NearRTRIC","CU","DU"];
    run_summary.HostsWithInputsRate_All = mean(hosts_with_inputs_any);
    for t = 1:4
        mask = (lvl==t);
        run_summary.("HostsWithInputsRate_" + tierName(t)) = ...
            (sum(hosts_with_inputs_any(mask)) / max(sum(mask),1));
    end
    
    % --- NEW: served nodes by *host* tier (who serves the coverage?) ---
    % β is M×N×N; for each covered node there is exactly one (m,host) with β=1.
    for t = 1:4
        served_by_tier = sum(sol.beta(:, lvl==t, :), 'all');
        run_summary.("ServedNodesByHostTier_" + tierName(t)) = served_by_tier;
    end
    
    
    
    % --- unplaced KPIs (in case omega had none for some KPI) ---
    unplaced = find(sum(omega,2) == 0);
    run_summary.UnplacedKPI_Count = numel(unplaced);
    
    
    
    % Rates & counts per mode / profile (Must-add #1)
    for k = 1:numel(mode_keys)
        run_summary.("ScopeModeCount_"   + mode_keys(k)) = mode_counts(k);
        run_summary.("FulfilledByMode_"  + mode_keys(k)) = served_by_mode(k);
        run_summary.("ServedRateByMode_" + mode_keys(k)) = served_rate_by_mode(k);
    end
    for i = 1:P
        suf = regexprep(lower(string(pnames(i))), '[^a-z0-9]+', '_');
        c = char(suf); if isempty(c) || ~isletter(c(1)), suf = "k_" + suf; end
        run_summary.("ReqsPerProfile_"         + suf) = counts_by_id(i);
        run_summary.("FulfilledByProfile_"     + suf) = served_by_id(i);
        run_summary.("ServedRateByProfile_"    + suf) = served_rate_by_profile(i);
        run_summary.("HighPriTotal_"           + suf) = hp_total(i);
        run_summary.("HighPriServed_"          + suf) = hp_served(i);
        run_summary.("HighPriRate_"            + suf) = hp_rate(i);
    end
    
    % Fairness (Must-add #3)
    run_summary.GiniCPUUtilization      = gini_cpu;
    run_summary.GiniDeploymentsPerNode  = gini_deps;
    
    
    
    % Per-model metrics
    sel_per_model = squeeze(sum(sum(sol.beta,3),2));   % M×1  (# covered nodes served by model m)
    dep_per_model = sum(sol.X_bin,2);                  % M×1  (# hosts where model m is deployed)
    
    % Load per deployment (how “busy” the average deployment of model m is)
    avg_nodes_per_deploy = zeros(size(dep_per_model));
    mask = dep_per_model > 0;
    avg_nodes_per_deploy(mask) = sel_per_model(mask) ./ dep_per_model(mask);
    
    % Sanity: with single-selector, total selections == N (one per covered node)
    assert(abs(sum(sel_per_model) - topo.N) < 1e-9, 'β sum should equal N.');
    
    % Store in run_summary (compact per-model view)
    for m=1:numel(sel_per_model)
        run_summary.("SelectionsPerModel_" + m)        = sel_per_model(m);
        run_summary.("DeploymentsPerModel_" + m)       = dep_per_model(m);
        run_summary.("AvgNodesPerDeployment_" + m)     = avg_nodes_per_deploy(m);
    end
    
    
    % Selections per host (how many covered nodes each host serves)
    host_sel = squeeze(sum(sol.beta, [1 3]));  % 1×N
    host_sel = host_sel(:);                    % N×1
    
    % Compact summaries
    run_summary.HostSelectionMax        = max(host_sel);
    run_summary.HostSelectionMean       = mean(host_sel);
    run_summary.HostSelectionP95        = prctile(host_sel,95);
    run_summary.HostSelectionZeroCount  = sum(host_sel==0);
    run_summary.HostSelectionGini       = gini_index(host_sel);  % you already have gini_index()
    
    
    % ------------------------- Per-interface BW stats ------------------------- %
    % Assumes:
    %   bw_usage (N×N×J): absolute usage on each directed link (same units as caps)
    %   bw_util  (N×N×J): usage / cap on each directed link
    %   topo.bw_threshold (N×N×J): link capacities (0 where no link)
    %   J == 4 with mapping: 1=E2, 2=A1, 3=O1, 4=F1
    iface_names = {'E2','A1','O1','F1'};
    for j = 1:4
        name = iface_names{j};
        slice_usage = bw_usage(:,:,j);
        slice_util  = bw_util(:,:,j);
    
        % Consider only positive-capacity links
        cap_mask = topo.bw_threshold(:,:,j) > 0;
        use_mask = cap_mask & (slice_usage > 0);
    
        total_usage = sum(slice_usage, 'all');
        if any(cap_mask, 'all')
            max_util = max(slice_util(cap_mask));
            avg_util = mean(slice_util(cap_mask));
        else
            max_util = 0;
            avg_util = 0;
        end
    
        % NEW: Used links (with >0 usage)
        used_links = nnz(use_mask);
    
        run_summary.("BWTotalUsage_" + name) = total_usage;
        run_summary.("BWMaxUtil_"    + name) = max_util;
        run_summary.("BWAvgUtil_"    + name) = avg_util;
        run_summary.("BWUsedLinks_"  + name) = used_links;
    end
    run_summary.BWTotalUsage = run_summary.BWTotalUsage_E2 + run_summary.BWTotalUsage_A1 ...
                             + run_summary.BWTotalUsage_O1 + run_summary.BWTotalUsage_F1;   % total KPM traffic over all links (same units as caps)

    % --------- effective thresholds per node n (match the Acc/F1 logic) ---------%
    Y = sol.y_bin(:);             % R×1 (fulfilled flags)
    R = numel(Y);  N = topo.N;

    acc_req = requests.acc_threshold;   % R×N
    f1_req  = requests.f1_threshold;    % R×N
    lat_req = requests.lat_threshold;   % R×N  (request latency ceilings)

    % Org/tier fallbacks (latency): one scalar per tier -> expand to N
    tier_of_n = topo.level(:);   % 1..4
    lat_fb_by_tier = DP.fallback_profile.latencyRanges(:);  % [NonRT;nRT;CU;DU]×1
    lat_fb_row = lat_fb_by_tier(tier_of_n).';               % 1×N

    orgAccRow = org.accuracy_threshold(:).';
    orgF1Row  = org.f1_threshold(:).';

    thrA_mat = bsxfun(@times, Y, acc_req) + bsxfun(@times, (1-Y), repmat(orgAccRow, R, 1)); % R×N
    thrF_mat = bsxfun(@times, Y, f1_req ) + bsxfun(@times, (1-Y), repmat(orgF1Row,  R, 1)); % R×N
    thrL_mat = bsxfun(@times, Y, lat_req ) + bsxfun(@times, (1-Y), repmat(lat_fb_row, R, 1));% R×N

    if accuracy_sign >= 0, thrA_eff = max(thrA_mat,[],1).'; else, thrA_eff = min(thrA_mat,[],1).'; end
    if f1_score_sign  >= 0, thrF_eff = max(thrF_mat,[],1).'; else, thrF_eff = min(thrF_mat,[],1).'; end
    % Latency is "≤" (minimize): strictest active request = MIN; else fallback
    thrL_eff = min(thrL_mat, [], 1).';   % N×1

    % --- request-aware eligibility α_req(m,h,n) ---
    M = size(sol.X_bin,1);
    alpha_req = false(M, N, N);

    % Base eligibility from placement & security (already includes has_input)
    elig = sol.X_bin & any(sec_coverage_avail, 3);   % M×N (can serve at least one node)
    % If you want per-(m,h,n) security gating, use sec_coverage_avail(:,:,n) below.

    for n = 1:N
        % Perf gates (handle signs)
        if accuracy_sign >= 0
            acc_ok = (accuracy_values >= thrA_eff(n));
        else
            acc_ok = (accuracy_values <= thrA_eff(n));
        end
        if f1_score_sign >= 0
            f1_ok  = (f1_score_values >= thrF_eff(n));
        else
            f1_ok  = (f1_score_values <= thrF_eff(n));
        end
        perf_ok_m = acc_ok & f1_ok;              % M×1

        % Latency gate: use your current per-(m,h) latency proxy; if you have end-to-end(m,h→n), use that here instead
        lat_ok_mh = (latency_values <= thrL_eff(n));   % M×N

        % Security/KPI reach per (m,h,n)
        sec_ok_mh = squeeze(sec_coverage_avail(:,:,n)); % M×N logical

        % Request-aware α
        alpha_req(:,:,n) = (lat_ok_mh & sec_ok_mh) & (perf_ok_m * ones(1,N)) & sol.X_bin;
    end

    % ---- request-aware redundancy per node
    coverCounts_req          = squeeze(sum(alpha_req,[1 2])); % N×1
    covered_req              = coverCounts_req >= 1;
    single_cover_req         = coverCounts_req == 1;
    redundant_cover_req      = coverCounts_req >= 2;

    run_summary.RequestAware_CoverageRate      = mean(covered_req);
    run_summary.RequestAware_ExactlyOneRate    = mean(single_cover_req);
    run_summary.RequestAware_RedundantRate     = mean(redundant_cover_req);
    run_summary.RequestAware_MultiplicityMean  = mean(coverCounts_req(covered_req));
    run_summary.RequestAware_MultiplicityP95   = prctile(coverCounts_req(covered_req),95);


    % ----------- Cross-tier coverage (host tier -> target tier) ----------- %
    lvl = topo.level(:)';                     % 1..4 for both hosts and targets
    CrossTierCounts = zeros(4,4);
    for th = 1:4
        for tn = 1:4
            CrossTierCounts(th,tn) = sum( sol.beta(:, lvl==th, lvl==tn), 'all' );
        end
    end
    total_served = sum(CrossTierCounts,'all');
    if total_served > 0
        CrossTierShare = CrossTierCounts / total_served;
    else
        CrossTierShare = zeros(4,4);
    end

    % Flatten to run_summary (compact, plottable later)
    tiers = ["NonRTRIC","NearRTRIC","CU","DU"];
    for th = 1:4
        for tn = 1:4
            key = "CrossTierCount_" + tiers(th) + "_to_" + tiers(tn);
            run_summary.(key) = CrossTierCounts(th,tn);
            key = "CrossTierShare_" + tiers(th) + "_to_" + tiers(tn);
            run_summary.(key) = CrossTierShare(th,tn);
        end
    end
    
    % -------------------- Issues / edge cases (compact bitmask) ------------- %
    % We record the checks as:
    %   HasIssues (logical), IssueCount, IssueBits (uint32), IssueList (string)
    % Bits (0-based):
    % 0: CPUCap<=0, 1: BWCap<=0, 2: NaNInfInPerfTables, 3: SigmaShapeMismatch,
    % 4: NoRequests, 5: NoFulfilled, 6: CPUOverUtil, 7: BWOverUtil,
    % 8: UncoveredNodes, 9: UnknownScopeModes,
    % --- NEW bits ---
    % 10: HostsWithNoInputsExist
    % 11: PlacementsOnNoInputHosts
    % 12: ShareOFF_DUKPI_ReachCU
    % 13: ShareON_DUKPI_NotReachCU
    % 14: RoleViolationsPresent
    % 15: NoSelfLocalKPIReach
    % 16: MILP_Infeasible
    
    % 1) CPU cap <= 0
    c1 = any(topo.cpu_threshold <= 0);
    
    % 2) Negative BW caps (zeros are allowed for non-links)
    c2 = any(topo.bw_threshold(:) < 0);
    
    % 3) Any NaN/Inf in performance/value tables
    c3 = any(~isfinite(latency_values(:))) ...
       || any(~isfinite(accuracy_values(:))) ...
       || any(~isfinite(f1_score_values(:)));
    
    % 4) Sigma shape mismatch
    sz_sigma = size(topo.sigma);
    c4 = ~(numel(sz_sigma)==5 && sz_sigma(1)==N && sz_sigma(2)==N ...
          && sz_sigma(3)==J && sz_sigma(4)==D && sz_sigma(5)==N);
    
    % 5) No requests
    c5 = (R == 0);
    
    % 6) No fulfilled requests
    c6 = (num_requests_mapped == 0);
    
    % 7) CPU over-utilization (>100%)
    c7 = any(cpu_util_finite > 1 + tol);
    
    % 8) BW over-utilization (>100%) on positive-cap links
    c8 = any(bw_vals > 1 + tol);
    
    % 9) Uncovered nodes (∑α < 1)
    c9 = any(coverCounts(:) + tol < 1);
    
    % 10) Unknown scope modes observed
    known_modes = mode_keys;
    unknown_modes = setdiff(unique(modes_raw), known_modes);
    c10 = ~isempty(unknown_modes);
    
    % --- NEW: KPI/placement/policy consistency checks (case-agnostic) ---
    % Recompute or reuse kpi_reach/has_input safely (guards)
    if ~exist('kpi_reach','var') || isempty(kpi_reach)
        % Collapse sigma -> reachability D×N and gate by omega_avail
        reach_by_sigma = squeeze(any(any(any(topo.sigma,1),2),3));     % D×N logical
        if D == N
            reach_by_sigma = reach_by_sigma | diag(any(omega~=0,1));   % keep local consumption
        end
        gate = reach_by_sigma & logical(omega_avail);                   % D×N
        kpi_reach = (omega ~= 0) * double(gate) > 0;                    % K×N logical
    end
    if ~exist('has_input','var') || isempty(has_input)
        % Legacy 2-D fallback (host-only, not per-covered-node) — kept only so
        % this block doesn't error if ever invoked standalone; in the normal
        % execution path has_input is always already set above as M×host×covered.
        has_input_2d = (double(kpi_need) * double(kpi_reach)) > 0;         % M×N logical
        has_input = repmat(has_input_2d, 1, 1, N);
    end

    % 11) Hosts with zero reachable input for any (model, covered node)
    hosts_no_input = squeeze(all(all(~has_input,1),3))';   % 1×N
    c11 = any(hosts_no_input);

    % 12) Placements on hosts with no covered-node they could ever serve
    X = sol.X_bin; if isempty(X), X = false(M,N); end
    bad_no_input = X & ~any(has_input,3);
    c12 = any(bad_no_input,'all');
    run_summary.BadPlacements_Total = nnz(bad_no_input);

    % 13) DU→CU sharing policy consistency via actual reachability
    lvl = topo.level(:).';
    cu_nodes = find(lvl==3);
    ids_du = getfield_or_empty(registry.idx, 'DU_E2');
    reach_du_to_cu = false;
    if ~isempty(cu_nodes) && ~isempty(ids_du)
        reach_du_to_cu = any(kpi_reach(ids_du, cu_nodes), 'all');
    end
    c13 = (~du_kpi_at_cu) && reach_du_to_cu;                       % Share OFF but DU KPIs leak to CU
    c14 = (du_kpi_at_cu) && (~reach_du_to_cu) && ~isempty(cu_nodes);% Share ON but none reach CU
    
    % 14) “Strict role” heuristic (warn-only)
    % (Deprecated: we now allow placement anywhere inputs are fully available.)
    % Deprecate the old role policy warning (bit 15):
    c15 = false;   % RoleViolationsPresent (deprecated)
    
    % 15) Self-local KPI reach safety (producer should be able to consume own KPI)
    self_local_ok = true;
    if D == N
        reach_by_sigma = squeeze(any(any(any(topo.sigma,1),2),3)); % D×N
        reach_by_sigma = reach_by_sigma | diag(any(omega~=0,1));   % ensure local fallback
        dvec = diag(reach_by_sigma);
        if ~isempty(dvec)
            self_local_ok = all(dvec);
        end
    end
    c16 = ~self_local_ok;
    
    % 16) MILP status
    c17 = (sol.exitflag <= 0);
    
    % Assemble conditions/labels
    conds = [c1 c2 c3 c4 c5 c6 c7 c8 c9 c10 c11 c12 c13 c14 c15 c16 c17];
    labels = [ ...
        "CPUCap<=0", ...
        "BWCap<0", ...
        "NaNInfInPerfTables", ...
        "SigmaShapeMismatch", ...
        "NoRequests", ...
        "NoFulfilled", ...
        "CPUOverUtil", ...
        "BWOverUtil", ...
        "UncoveredNodes", ...
        "UnknownScopeModes", ...
        "HostsWithNoInputsExist", ...
        "PlacementsOnNoInputHosts", ...
        "ShareOFF_DUKPI_ReachCU", ...
        "ShareON_DUKPI_NotReachCU", ...
        "RoleViolationsPresent", ...
        "NoSelfLocalKPIReach", ...
        "MILP_Infeasible" ...
    ];
    
    labels(15) = "Deprecated_RolePolicy";   % keep indices stable
    
    issueBits = uint32(0);
    issueList = strings(0,1);
    for i = 1:numel(conds)
        if conds(i)
            issueBits = bitor(issueBits, bitshift(uint32(1), i-1));  % set bit (i-1)
            issueList(end+1,1) = labels(i);
        end
    end
    run_summary.HasIssues  = any(conds);
    run_summary.IssueCount = sum(conds);
    run_summary.IssueBits  = issueBits;
    run_summary.IssueList  = strjoin(issueList, ';');   % empty string when none
    
    
    
    % ============================== helpers =============================== %
    function out = accumarray_safe(subs, vals, sz)
        subs = subs(:); vals = vals(:);
        if isempty(subs)
            out = zeros(sz);
        else
            out = accumarray(subs, vals, sz, @sum, 0);
        end
    end
    
    
    function m = mean0(x)
        if isempty(x), m = 0; else, m = mean(x); end
    end
    
    
    function r = safe_div(a,b)
        if b<=0, r = 0; else, r = a/b; end
    end
    
    
    function g = gini_index(x)
        x = x(:);
        x = x(isfinite(x));
        x = x(~isnan(x));
        x = x(x>=0);            % Gini defined on non-negatives here
        n = numel(x);
        if n==0, g = 0; return; end
        s = sum(x);
        if s <= eps, g = 0; return; end
        x = sort(x);
        g = (2*sum((1:n)'.*x)/(n*s)) - (n+1)/n;
    end
    
    
    % For the main part
    function v = getfield_or_empty(s, f)
        if isfield(s, f) && ~isempty(s.(f))
            v = s.(f);
        else
            v = [];
        end
    end


    
    
    
    % turn your struct into a one‐row table
    run_summary_table = struct2table(run_summary);
    
    % then append or write
    log_file = sprintf('result_bw_highspy_%s_perf_%.2f_cpu_%.2f_req_%.2f%s.csv', ...
                   baseline_method, perf_w_frac, cpu_w_frac, req_w_frac, bw_tag);
    assert_same_header(log_file, run_summary_table);


    success = safe_append_table_csv(log_file, run_summary_table, 'Verify', false);

    if ~success
        time_str = char(datetime("now", "Format", "yyyyMMdd_HHmmss"));
        fallback = sprintf('result_bw_highspy_%s_perf_%.2f_cpu_%.2f_req_%.2f%s.seed_%d.failed.%s.%d.csv', ...
            baseline_method, perf_w_frac, cpu_w_frac, req_w_frac, bw_tag, rngSeed, time_str, feature('getpid'));
        try
            writetable(run_summary_table, fallback);
            warning("algo_bw_highspy:writefallback", "Append failed; also logged to fallback file %s", fallback);
        catch fbErr
            warning("algo_bw_highspy:writefallbackfail", ...
                "Append failed and fallback write also failed: %s", fbErr.message);
        end
    end

end


function assert_same_header(log_file, T)
%ASSERT_SAME_HEADER  Stop if log_file exists with a header other than the one T would write.
%   safe_append_table_csv writes a header only when it creates the file and then appends rows
%   without comparing columns, so a row with other columns would land under the wrong header.
%   The expected header is the first line writetable gives for T.
    if ~isfile(log_file)
        return
    end
    probe = [tempname '_header.csv'];
    cleanup = onCleanup(@() delete_if_file(probe));
    writetable(T, probe);
    expected = read_first_line(probe);
    found = read_first_line(log_file);
    if ~strcmp(expected, found)
        error('algo_bw_highspy:header', ...
            'The header of %s differs from the columns of this run; nothing was appended.', log_file);
    end
end

function line = read_first_line(path)
    fid = fopen(path, 'r');
    assert(fid > 0, 'algo_bw_highspy:header', 'Cannot read %s.', path);
    line = fgetl(fid);
    fclose(fid);
    if ~ischar(line), line = ''; end
    line = strtrim(line);
end

function delete_if_file(path)
    if isfile(path)
        delete(path);
    end
end
