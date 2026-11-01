function topo = generate_topology_node_ratio(numNearRT, cu_per_nearRT, du_per_cu, ...
                                             cpuLimits, initCPULimits, bwLimits, J, source_nodes)
% GENERATE_TOPOLOGY_NODE_RATIO
% ------------------------------------------------------------------------------
% Build a layered RAN analytics topology where **degrees are fixed by ratios**:
%   • Each Near-RT is connected to exactly `cu_per_nearRT` CUs (via E2).
%   • Each CU      is connected to exactly `du_per_cu` DUs (via F1).
% The implied totals are:
%     numCU = numNearRT * cu_per_nearRT
%     numDU = numCU     * du_per_cu
%
% USAGE:
%   topo = GENERATE_TOPOLOGY_NODE_RATIO(numNearRT, cu_per_nearRT, du_per_cu, ...
%                                       cpuLimits, initCPULimits, bwLimits, J)
%   topo = GENERATE_TOPOLOGY_NODE_RATIO(..., source_nodes)
%
% RETURNS struct topo with:
%   interfaces      : N×N×J   logical adjacency for {E2=1, A1=2, O1=3, F1=4}
%   sigma           : N×N×J×D×N logical KPI path inclusion (directional)
%                     σ(nd,ndd,j,d,n) = true means directed link nd→ndd on
%                     interface j lies on the KPI path from source d
%                     (at topo.source_nodes(d)) to host n.
%   bw_threshold    : N×N×J   numeric per-link capacity (0 ⇒ no link)
%   cpu_threshold   : N×1     numeric CPU caps
%   init_cpu_values : N×1     numeric cold-start CPU cost (applied if activated)
%   level           : N×1     node tier (1=Non-RT, 2=Near-RT, 3=CU, 4=DU)
%   N               : scalar  # nodes
%   D               : scalar  # sources
%   source_nodes    : D×1     mapping source index d → node id in 1..N
%
% INTERFACE POLICY (adjacency symmetric; σ is KPI-directional):
%   • A1 (j=2): Non-RT ↔ Near-RT
%       σ includes: none — no KPI diet in the current model design
%       originates over A1. Adjacency/bw_threshold are still populated
%       (the link exists physically), only σ is empty.
%   • O1 (j=3): Non-RT ↔ {Near-RT, CU, DU}
%       σ includes: {Near-RT, CU, DU}→Non-RT
%   • E2 (j=1): {CU, DU} ↔ Near-RT
%       σ includes: {CU, DU}→Near-RT
%   • F1 (j=4): CU ↔ DU
%       σ includes: DU→CU
%
% NOTES:
%   • Local source→host (d at the same node n) does not use σ.
%   • One Non-RT node is assumed (tier 1, node id = 1), same as your original.
%   • Degrees are EXACT (no "at least one" heuristic). This enables clean sweeps.
%   • No RNG seed is set here; use your main script's rng(...) to control layouts.
%
% INPUTS (same tier knobs/caps as your previous generator):
%   numNearRT       – number of Near-RT RICs (level 2)  [positive integer]
%   cu_per_nearRT   – CUs per Near-RT                   [positive integer]
%   du_per_cu       – DUs per CU                        [positive integer]
%   cpuLimits       – struct with fields .nonRT, .nearRT, .CU, .DU
%   initCPULimits   – struct with fields .nonRT, .nearRT, .CU, .DU
%   bwLimits        – struct with fields (same names as before):
%                        .E2_nearRT_CU, .E2_nearRT_DU,
%                        .A1_nonRT_nearRT,
%                        .O1_nonRT_nearRT, .O1_nonRT_CU, .O1_nonRT_DU,
%                        .F1_CU_DU
%   J               – number of interface types (≥ 4)
%   source_nodes    – (optional) D×1 list mapping source index d→node id in 1..N.
%                     When omitted/empty, defaults to D=N with one source per node.
% ------------------------------------------------------------------------------

    % ---- Basic validation ----
    assert(J>=4, 'J must be ≥ 4 (E2, A1, O1, F1).');
    validateattributes(numNearRT,    {'numeric'},{'scalar','integer','positive'});
    validateattributes(cu_per_nearRT,{'numeric'},{'scalar','integer','positive'});
    validateattributes(du_per_cu,    {'numeric'},{'scalar','integer','positive'});

    % Implied totals
    numCU = numNearRT * cu_per_nearRT;
    numDU = numCU     * du_per_cu;

    % ---- Tiered node indices (contiguous id ranges per tier) ----
    lvl1 = 1;                                   % Non-RT (exactly one)
    lvl2 = 2 : (1+numNearRT);                   % Near-RT
    lvl3 = max(lvl2)+1 : max(lvl2)+numCU;       % CUs
    lvl4 = max(lvl3)+1 : max(lvl3)+numDU;       % DUs

    topo.level = [1; repmat(2,numNearRT,1); repmat(3,numCU,1); repmat(4,numDU,1)];
    N = numel(topo.level);
    topo.N = N;

    % ---- Sources (Option A). If omitted: D=N, one source at each node. ----
    if nargin < 8 || isempty(source_nodes)
        source_nodes = (1:N).';
    else
        source_nodes = source_nodes(:);
        assert(all(source_nodes>=1 & source_nodes<=N), 'source_nodes must be in 1..N');
    end
    D = numel(source_nodes);
    topo.D = D;
    topo.source_nodes = source_nodes;

    % ---- Preallocate (logical where appropriate) ----
    topo.interfaces       = false(N,N,J);     % adjacency (symmetric)
    topo.bw_threshold     = zeros (N,N,J);    % capacities
    topo.sigma            = false(N,N,J,D,N); % KPI path inclusion (directional)
    topo.cpu_threshold    = zeros (N,1);
    topo.init_cpu_values  = zeros (N,1);

    % ---- CPU thresholds and cold-start costs per tier ----
    topo.cpu_threshold(lvl1)   = cpuLimits.nonRT;
    topo.cpu_threshold(lvl2)   = cpuLimits.nearRT;
    topo.cpu_threshold(lvl3)   = cpuLimits.CU;
    topo.cpu_threshold(lvl4)   = cpuLimits.DU;

    topo.init_cpu_values(lvl1) = initCPULimits.nonRT;
    topo.init_cpu_values(lvl2) = initCPULimits.nearRT;
    topo.init_cpu_values(lvl3) = initCPULimits.CU;
    topo.init_cpu_values(lvl4) = initCPULimits.DU;

    % ---- A1 (j=2): Non-RT ↔ Near-RT (adjacency/bw only — σ carries no A1 entries) ----
    topo.interfaces(lvl1, lvl2, 2) = true;
    topo.interfaces(lvl2, lvl1, 2) = true;
    topo.bw_threshold(lvl1, lvl2, 2) = bwLimits.A1_nonRT_nearRT;  % Non-RT→Near-RT cap
    topo.bw_threshold(lvl2, lvl1, 2) = bwLimits.A1_nonRT_nearRT;  % Near-RT→Non-RT cap

    % ---- O1 (j=3): Non-RT ↔ {Near-RT, CU, DU} (adjacency symmetric; σ toward Non-RT) ----
    nr_nodes = lvl2; cu_nodes = lvl3; du_nodes = lvl4;
    others = [nr_nodes, cu_nodes, du_nodes];
    topo.interfaces(lvl1, others, 3) = true;
    topo.interfaces(others, lvl1, 3) = true;

    topo.bw_threshold(lvl1, nr_nodes, 3) = bwLimits.O1_nonRT_nearRT;  % Non-RT→Near-RT (σ not used for this dir)
    topo.bw_threshold(nr_nodes, lvl1, 3) = bwLimits.O1_nonRT_nearRT;  % Near-RT→Non-RT  (σ uses this)
    topo.bw_threshold(lvl1, cu_nodes, 3) = bwLimits.O1_nonRT_CU;      % Non-RT→CU       (σ not used for this dir)
    topo.bw_threshold(cu_nodes, lvl1, 3) = bwLimits.O1_nonRT_CU;      % CU→Non-RT       (σ uses this)
    topo.bw_threshold(lvl1, du_nodes, 3) = bwLimits.O1_nonRT_DU;      % Non-RT→DU       (σ not used for this dir)
    topo.bw_threshold(du_nodes, lvl1, 3) = bwLimits.O1_nonRT_DU;      % DU→Non-RT       (σ uses this)

    % ---- FIXED-DEGREE CONNECTIVITY (the core of ratios mode) ----
    % CU → Near-RT (E2). EXACTLY cu_per_nearRT CUs per Near-RT.
    cu2nr_idx  = assign_fixed_degree_children(numNearRT, cu_per_nearRT);  % 1..numNearRT (length numCU)
    cu2nr_node = nr_nodes(cu2nr_idx);                                      % node id of bound Near-RT for each CU

    % Build E2 adjacency & caps for CU↔Near-RT
    for i = 1:numCU
        cu = cu_nodes(i);
        nr = cu2nr_node(i);
        topo.interfaces(nr, cu, 1) = true;
        topo.interfaces(cu, nr, 1) = true;
        topo.bw_threshold(nr, cu, 1) = bwLimits.E2_nearRT_CU;   % Near-RT→CU (unused by σ)
        topo.bw_threshold(cu, nr, 1) = bwLimits.E2_nearRT_CU;   % CU→Near-RT (σ uses this)
    end

    % DU → CU (F1). EXACTLY du_per_cu DUs per CU.
    du2cu_idx  = assign_fixed_degree_children(numCU, du_per_cu);           % 1..numCU (length numDU)
    du2cu_node = cu_nodes(du2cu_idx);                                      % CU node bound to each DU
    du2nr_node = cu2nr_node(du2cu_idx);                                    % The Near-RT of that CU (for DU↔Near-RT E2)

    % Build F1 adjacency & caps for DU↔CU
    for i = 1:numDU
        du = du_nodes(i);
        cu = du2cu_node(i);
        topo.interfaces(cu, du, 4) = true;
        topo.interfaces(du, cu, 4) = true;
        topo.bw_threshold(cu, du, 4) = bwLimits.F1_CU_DU;          % CU→DU (unused by σ)
        topo.bw_threshold(du, cu, 4) = bwLimits.F1_CU_DU;          % DU→CU (σ uses this)
    end

    % Also bind DU ↔ Near-RT via E2 so DU can share to its CU's Near-RT.
    for i = 1:numDU
        du = du_nodes(i);
        nr = du2nr_node(i);
        topo.interfaces(nr, du, 1) = true;
        topo.interfaces(du, nr, 1) = true;
        topo.bw_threshold(nr, du, 1) = bwLimits.E2_nearRT_DU;      % Near-RT→DU (unused by σ)
        topo.bw_threshold(du, nr, 1) = bwLimits.E2_nearRT_DU;      % DU→Near-RT (σ uses this)
    end

    % ---- Post-build assertions: exact degrees on tier-below links ----
    % Every Near-RT should have EXACTLY cu_per_nearRT CU neighbors via E2 (j=1)
    nr_has_deg = arrayfun(@(nr) nnz(topo.interfaces(nr, topo.level==3, 1)), nr_nodes);
    assert(all(nr_has_deg == cu_per_nearRT), 'Some Near-RTs do not have exactly cu_per_nearRT CUs on E2.');

    % Every CU should have EXACTLY du_per_cu DU neighbors via F1 (j=4)
    cu_has_deg = arrayfun(@(cu) nnz(topo.interfaces(cu, topo.level==4, 4)), cu_nodes);
    assert(all(cu_has_deg == du_per_cu), 'Some CUs do not have exactly du_per_cu DUs on F1.');

    % Each DU should have EXACTLY ONE Near-RT neighbor via E2 (through its CU's NR)
    du_nr_deg = arrayfun(@(du) nnz(topo.interfaces(du, topo.level==2, 1)), du_nodes);
    assert(all(du_nr_deg == 1), 'Some DUs do not have exactly one Near-RT neighbor on E2.');

    % ---- σ population: KPI-only direction policy (one-hop), identical to original ----
    % Build node→sources lookup: which source indices d sit at node s?
    sourcesAtNode = cell(N,1);
    for d = 1:D
        s = source_nodes(d);
        sourcesAtNode{s}(end+1) = d;  %#ok<AGROW>
    end

    % Helper to mark σ for all sources at node u toward host v on interface j
    function mark_sigma(u,v,j)
        dlist = sourcesAtNode{u};
        if ~isempty(dlist)
            topo.sigma(u, v, j, dlist, v) = true;
        end
    end

    % --- O1 (j=3): {Near-RT, CU, DU} → Non-RT in σ ---
    for nr = nr_nodes
        if topo.interfaces(nr, lvl1, 3), mark_sigma(nr, lvl1, 3); end
    end
    for cu = cu_nodes
        if topo.interfaces(cu, lvl1, 3), mark_sigma(cu, lvl1, 3); end
    end
    for du = du_nodes
        if topo.interfaces(du, lvl1, 3), mark_sigma(du, lvl1, 3); end
    end

    % --- E2 (j=1): CU→Near-RT and DU→Near-RT in σ ---
    for i = 1:numCU
        cu = cu_nodes(i); nr = cu2nr_node(i);
        if topo.interfaces(cu, nr, 1), mark_sigma(cu, nr, 1); end
    end
    for i = 1:numDU
        du = du_nodes(i); nr = du2nr_node(i);
        if topo.interfaces(du, nr, 1), mark_sigma(du, nr, 1); end
    end

    % --- F1 (j=4): DU→CU in σ ---
    for i = 1:numDU
        du = du_nodes(i); cu = du2cu_node(i);
        if topo.interfaces(du, cu, 4), mark_sigma(du, cu, 4); end
    end

    % ---- Done. ----
    % Everything else (A1/O1/E2/F1 policies and shapes) matches your original.
    % This function relies on the caller's RNG seed for reproducibility (randperm).

    % ================= local helper =================
    function child2parent = assign_fixed_degree_children(numParents, degreePerParent)
    % ASSIGN_FIXED_DEGREE_CHILDREN
    % Returns a 1×(numParents*degreePerParent) vector with entries in 1..numParents.
    % Each parent id appears **exactly** degreePerParent times (fixed-degree),
    % and the resulting list is uniformly permuted (using current RNG state).
        totalChildren = numParents * degreePerParent;
        parent_list = repelem(1:numParents, degreePerParent);   % exact degree
        % Randomize assignment (uniform over permutations)
        child2parent = parent_list(randperm(totalChildren));
    end

end
