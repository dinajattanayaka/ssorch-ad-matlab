function topo = generate_topology(numNearRT, numCU, numDU, cpuLimits, initCPULimits, bwLimits, J, source_nodes)
% GENERATE_TOPOLOGY
%   Build a layered RAN analytics topology with parallel interfaces and
%   a KPI-directional σ tensor. Ensures tier-below connectivity:
%     • Each Near-RT RIC has ≥1 CU over E2       (when numCU ≥ numNearRT)
%     • Each CU        has ≥1 DU over F1         (when numDU ≥ numCU)
%
% USAGE:
%   topo = GENERATE_TOPOLOGY(numNearRT, numCU, numDU, cpuLimits, initCPULimits, bwLimits, J)
%   topo = GENERATE_TOPOLOGY(..., source_nodes)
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
%   Inputs:
%     numNearRT     – number of Near-RT RICs (level 2)
%     numCU         – number of CUs (level 3)
%     numDU         – number of DUs (level 4)
%     cpuLimits     – struct with fields .nonRT, .nearRT, .CU, .DU
%     initCPULimits – struct with fields .nonRT, .nearRT, .CU, .DU
%     bwLimits      – struct with fields:
%                        .E2_nearRT_CU, .E2_nearRT_DU,
%                        .A1_nonRT_nearRT,
%                        .O1_nonRT_nearRT, .O1_nonRT_CU, .O1_nonRT_DU,
%                        .F1_CU_DU
%     J             – number of interface types (≥ 4)
%     source_nodes  – (optional) D×1 list mapping source index d→node id in 1..N.
%                     When omitted/empty, defaults to D=N with one source per node.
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
%   • We build one-hop σ entries consistent with the tier fan-out. Multi-hop
%     routing can be layered on later by composing σ slices.
% ------------------------------------------------------------------------------

    assert(numNearRT>0 && numCU>0 && numDU>0, 'Counts must be positive.');
    assert(J>=4, 'J must be ≥ 4 (E2, A1, O1, F1).');

    %% 0) Tiered node indices (contiguous id ranges per tier)
    lvl1 = 1;                                   % Non-RT (exactly one)
    lvl2 = 2 : (1+numNearRT);                   % Near-RT
    lvl3 = max(lvl2)+1 : max(lvl2)+numCU;       % CUs
    lvl4 = max(lvl3)+1 : max(lvl3)+numDU;       % DUs
    topo.level = [1; repmat(2,numNearRT,1); repmat(3,numCU,1); repmat(4,numDU,1)];
    N = numel(topo.level);
    topo.N = N;

    %% 1) Sources (Option A). If omitted: D=N, one source at each node.
    if nargin < 8 || isempty(source_nodes)
        source_nodes = (1:N).';
    else
        source_nodes = source_nodes(:);
        assert(all(source_nodes>=1 & source_nodes<=N), 'source_nodes must be in 1..N');
    end
    D = numel(source_nodes);
    topo.D = D;
    topo.source_nodes = source_nodes;

    %% 2) Preallocate (logical where appropriate)
    topo.interfaces       = false(N,N,J);     % adjacency
    topo.bw_threshold     = zeros (N,N,J);    % capacities
    topo.sigma            = false(N,N,J,D,N); % KPI path inclusion
    topo.cpu_threshold    = zeros (N,1);
    topo.init_cpu_values  = zeros (N,1);

    %% 3) CPU thresholds and cold-start costs per tier
    topo.cpu_threshold(lvl1)   = cpuLimits.nonRT;
    topo.cpu_threshold(lvl2)   = cpuLimits.nearRT;
    topo.cpu_threshold(lvl3)   = cpuLimits.CU;
    topo.cpu_threshold(lvl4)   = cpuLimits.DU;

    topo.init_cpu_values(lvl1) = initCPULimits.nonRT;
    topo.init_cpu_values(lvl2) = initCPULimits.nearRT;
    topo.init_cpu_values(lvl3) = initCPULimits.CU;
    topo.init_cpu_values(lvl4) = initCPULimits.DU;

    %% 4) A1 (j=2): Non-RT ↔ Near-RT (adjacency symmetric; σ both KPI directions)
    topo.interfaces(lvl1, lvl2, 2) = true;
    topo.interfaces(lvl2, lvl1, 2) = true;
    topo.bw_threshold(lvl1, lvl2, 2) = bwLimits.A1_nonRT_nearRT;  % Non-RT→Near-RT cap
    topo.bw_threshold(lvl2, lvl1, 2) = bwLimits.A1_nonRT_nearRT;  % Near-RT→Non-RT cap

    %% 5) O1 (j=3): Non-RT ↔ {Near-RT, CU, DU} (adjacency symmetric; σ toward Non-RT)
    others = [lvl2, lvl3, lvl4];
    topo.interfaces(lvl1, others, 3) = true;
    topo.interfaces(others, lvl1, 3) = true;

    topo.bw_threshold(lvl1, lvl2, 3) = bwLimits.O1_nonRT_nearRT;  % Non-RT→Near-RT (σ not used for this dir)
    topo.bw_threshold(lvl2, lvl1, 3) = bwLimits.O1_nonRT_nearRT;  % Near-RT→Non-RT  (σ uses this)
    topo.bw_threshold(lvl1, lvl3, 3) = bwLimits.O1_nonRT_CU;      % Non-RT→CU       (σ not used for this dir)
    topo.bw_threshold(lvl3, lvl1, 3) = bwLimits.O1_nonRT_CU;      % CU→Non-RT       (σ uses this)
    topo.bw_threshold(lvl1, lvl4, 3) = bwLimits.O1_nonRT_DU;      % Non-RT→DU       (σ not used for this dir)
    topo.bw_threshold(lvl4, lvl1, 3) = bwLimits.O1_nonRT_DU;      % DU→Non-RT       (σ uses this)


    %% 5.1) Sanity: warn if counts cannot ensure ≥1 child per parent
    if numCU < numNearRT
        warning('generate_topology:CUshort', ...
            'numCU (%d) < numNearRT (%d): not every Near-RT can be paired with a CU.', numCU, numNearRT);
    end
    if numDU < numCU
        warning('generate_topology:DUshort', ...
            'numDU (%d) < numCU (%d): not every CU can be paired with a DU.', numDU, numCU);
    end



    %% 6) Connectivity-guaranteed pairing
    % 6a) CU → Near-RT (E2). Guarantee ≥1 CU per Near-RT if counts allow.
    cu_idx = 1:numCU;                 cu_nodes = lvl3;
    nr_idx = 1:numNearRT;             nr_nodes = lvl2;

    cu2nr_idx = assign_children_to_parents(numNearRT, numCU);      % returns 1..numNearRT per CU
    cu2nr_node = nr_nodes(cu2nr_idx);                               % node id of the bound Near-RT for each CU

    % Build E2 adjacency & caps for CU↔Near-RT
    for i = 1:numCU
        cu = cu_nodes(i);
        nr = cu2nr_node(i);
        topo.interfaces(nr, cu, 1) = true;
        topo.interfaces(cu, nr, 1) = true;
        topo.bw_threshold(nr, cu, 1) = bwLimits.E2_nearRT_CU;   % Near-RT→CU (unused by σ)
        topo.bw_threshold(cu, nr, 1) = bwLimits.E2_nearRT_CU;   % CU→Near-RT (σ uses this)
    end

    % 6b) DU → CU (F1). Guarantee ≥1 DU per CU if counts allow.
    du_idx = 1:numDU;                 du_nodes = lvl4;

    du2cu_idx  = assign_children_to_parents(numCU, numDU);         % returns 1..numCU per DU
    du2cu_node = cu_nodes(du2cu_idx);                               % CU node bound to each DU
    du2nr_node = cu2nr_node(du2cu_idx);                             % the Near-RT of that CU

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


    %% 6.1) Post-build assertions: tier-below links actually present
    % NOTE: use _chk-suffixed locals here, not nr_nodes/cu_nodes — §7 below
    % iterates `for nr = nr_nodes` / `for cu = cu_nodes` directly, which
    % requires them to stay the row vectors assigned in §6a/§6b. find() on
    % topo.level (a column vector) returns a column vector; a bare `for`
    % over a column vector runs its body once with the loop variable bound
    % to the whole vector, not once per element — reusing these names here
    % silently broke most of §7's per-node σ population.
    if numCU >= numNearRT
        % Every Near-RT should have ≥1 CU neighbor via E2 (j=1)
        nr_nodes_chk = find(topo.level==2);
        nr_has_cu = arrayfun(@(nr) any(topo.interfaces(nr, topo.level==3, 1)), nr_nodes_chk);
        assert(all(nr_has_cu), 'Some Near-RTs have no CU on E2');
    end
    if numDU >= numCU
        % Every CU should have ≥1 DU neighbor via F1 (j=4)
        cu_nodes_chk = find(topo.level==3);
        cu_has_du = arrayfun(@(cu) any(topo.interfaces(cu, topo.level==4, 4)), cu_nodes_chk);
        assert(all(cu_has_du), 'Some CUs have no DU on F1');
    end


    %% 7) σ population: KPI-only direction policy (one-hop)
    % Build node→sources lookup: which source indices d sit at node s?
    sourcesAtNode = cell(N,1);
    for d = 1:D
        s = source_nodes(d);
        sourcesAtNode{s}(end+1) = d; 
    end

    % Helper to mark σ for all sources at node u toward host v on interface j
    function mark_sigma(u,v,j)
        dlist = sourcesAtNode{u};
        if ~isempty(dlist)
            topo.sigma(u, v, j, dlist, v) = true;
        end
    end

    % --- A1 (j=2): no σ entries. No KPI diet in the current model design
    % originates over A1 (the interface-routing mask used downstream leaves
    % A1 unused) — σ carrying A1 entries would only add dead, all-zero-
    % coefficient bandwidth-constraint rows in the MILP's bandwidth block.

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

    %% 8) Done.
    % ========= local helper: balanced assignment with ≥1 per parent =========
    function child2parent = assign_children_to_parents(numParents, numChildren)
        % Returns a 1×numChildren vector with entries in 1..numParents.
        %
        % If numChildren ≥ numParents:
        %   - Every parent appears either floor(C/P) or floor(C/P)+1 times.
        %   - The subset of parents that get the +1 is chosen uniformly at random.
        %   - The final assignment is a uniform random permutation of that multiset.
        %
        % If numChildren < numParents:
        %   - Not enough children to cover all parents. We choose a most-balanced
        %     assignment by sampling 'numChildren' distinct parents uniformly
        %     (WITHOUT replacement) and giving each exactly one child.
        %     If you prefer independent draws WITH replacement instead, replace the
        %     randperm(...) line with:  randi(numParents, 1, numChildren).

        if numChildren >= numParents
            base = floor(numChildren / numParents);
            parent_list = repelem(1:numParents, base);
            rem = numChildren - numel(parent_list);
            if rem > 0
                parent_list = [parent_list, randperm(numParents, rem)]; % +1 to rem distinct parents
            end
            % Randomize which child gets which parent (uniform over permutations)
            child2parent = parent_list(randperm(numChildren));
        else
            % Most-balanced choice: choose 'numChildren' distinct parents uniformly.
            child2parent = randperm(numParents, numChildren);
            % If you prefer with-replacement instead:
            % child2parent = randi(numParents, 1, numChildren);
        end
    end

end
