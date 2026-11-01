function [topo_active, active_nodes] = select_active_nodes( ...
    topo, frac, levels, mode)
%SELECT_ACTIVE_NODES   Randomly deactivate a fraction of nodes in given levels
%
%   [topo_active, active_nodes] = SELECT_ACTIVE_NODES(topo, frac, levels, mode)
%
%   Inputs
%     topo            – original topology struct from generate_topology
%                       (expected to carry .D and .source_nodes if D≠N)
%     frac            – fraction ∈ [0,1] of the candidate nodes to deactivate
%     levels          – vector of levels allowed to deactivate (subset of [2,3,4])
%     mode            – 'cascade' or 'reparent'
%
%   Outputs
%     topo_active     – modified copy of topo; interfaces and (some) bw_threshold
%                       may change due to rewiring; σ is **fully rebuilt at the end**
%                       from interfaces + KPI direction policy (see below).
%     active_nodes    – N×1 logical mask (true=kept, false=deactivated)
%
% KPI-only σ direction policy (applied in a single rebuild pass):
%   • A1 (j=2): none — no KPI diet in the current model design originates
%       over A1. Adjacency/bw_threshold are untouched by this file either
%       way; only σ carries no A1 entries.
%   • O1 (j=3): {Near-RT, CU, DU} → Non-RT
%   • E2 (j=1): {CU, DU} → Near-RT
%   • F1 (j=4): DU → CU
% For each allowed directed adjacency u→v on interface j, we set:
%     sigma(u,v,j,d,v) = true    for all sources d whose source_nodes(d) == u
%
% Important modeling note (Option A semantics):
%   We do **not** zero interfaces or σ for inactive nodes. Inactivity affects hosting
%   (X(m,n)=0) and CPU cost, not link fabric. This keeps reactivation cheap and avoids
%   destroying link parameters. If you ever want the “strong mask” (inactive nodes
%   stop producing KPIs), implement that as an option inside the σ-rebuild helper.
% ------------------------------------------------------------------------------

    % Start from the original; mutate the working copy
    topo_active = topo;
    N    = topo.N;
    lvl  = topo_active.level(:);         % node levels: 1=non-RT,2=near-RT,3=CU,4=DU
    J    = size(topo.interfaces,3); %#ok<NASGU>  % kept for clarity; J=4 typically

    % --------- D≠N support: ensure D and source_nodes present (safe defaults) ---------
    if ~isfield(topo_active, 'D') || isempty(topo_active.D)
        topo_active.D = topo_active.N;                       % default D=N
    end
    if ~isfield(topo_active, 'source_nodes') || isempty(topo_active.source_nodes)
        topo_active.source_nodes = (1:topo_active.N);        % identity mapping
    end
    % Defensive shape checks (non-fatal; assert for coding errors)
    assert(numel(topo_active.source_nodes) == topo_active.D, ...
        'source_nodes length must equal topo_active.D');

    switch lower(mode)
        case 'cascade'
            %--------------------------------------------------------------
            % Deactivate whole downward subtrees ("cascade" mode)
            %--------------------------------------------------------------
            % Build directed adjacency Dmat for E2 (j=1) and F1 (j=4).
            % NOTE: we include an edge type only if its *parent level* is in `levels`.
            % ***** FIX (2025-09-11): directed parent->child graph *****
            Dmat = false(N,N);
            if ismember(2, levels)   % NR parents
                % E2: NR -> CU and NR -> DU
                Dmat(lvl==2, lvl==3) = topo.interfaces(lvl==2, lvl==3, 1);
                Dmat(lvl==2, lvl==4) = topo.interfaces(lvl==2, lvl==4, 1);
            end
            if ismember(3, levels)   % CU parents
                % F1: CU -> DU
                Dmat(lvl==3, lvl==4) = topo.interfaces(lvl==3, lvl==4, 4);
            end

            % Compute how many to kill
            candidates = find(ismember(lvl,levels));
            k = floor(frac * numel(candidates));

            % Random ordering of seeds
            seeds = candidates(randperm(numel(candidates)));
            active_nodes = true(N,1);
            total = 0;

            % Greedily remove entire subtrees until we've deactivated k nodes
            for s = seeds(:)'
                if ~active_nodes(s), continue; end
                % BFS from s down Dmat
                visited = false(N,1);
                queue = s; visited(s) = true;
                while ~isempty(queue)
                    p = queue(1); queue(1) = [];
                    nbrs = find(Dmat(p,:));
                    new  = nbrs(~visited(nbrs));
                    visited(new) = true;
                    queue = [queue; new(:)]; %#ok<AGROW>
                end
                subtree = find(visited);
                if total + numel(subtree) <= k
                    active_nodes(subtree) = false;
                    total = total + numel(subtree);
                    if total == k, break; end
                end
            end

            % If under‐k, knock off individual remaining candidates
            if total < k
                remaining = find(active_nodes & ismember(lvl,levels));
                nneed = min(k-total, numel(remaining));   % guard
                if nneed > 0
                    extras    = remaining(randperm(numel(remaining), nneed));
                    active_nodes(extras) = false;
                end
            end

            % Note: In cascade we do **not** rewire links; the fabric remains.
            % σ will be rebuilt from interfaces after this block.

        case 'reparent'
            %------------------------------------------------------------------
            % Deactivate k nodes at random, then "reparent" their children
            %------------------------------------------------------------------
            candidates = find(ismember(lvl,levels));
            k = floor(frac * numel(candidates));
            if k == 0
                active_nodes = true(N,1);
            else
                seeds = candidates(randperm(numel(candidates), k));
                active_nodes = true(N,1);
                active_nodes(seeds) = false;
            end

            % Process each level in ascending order
            for L = sort(levels)
                dead = find(~active_nodes & lvl==L);
                live = find(active_nodes & lvl==L);
                for p = dead'
                    % If no live at this level, kill all DOWNWARD children only —
                    % restricted to the same parent->child interface the switch
                    % below uses (E2 for NR, F1 for CU), not "any interface" (which
                    % would also catch p's own parent/Non-RT via E2/O1/A1 and
                    % incorrectly deactivate nodes outside `levels` entirely).
                    % Children discovered in the *current* topo_active.
                    if isempty(live)
                        switch lvl(p)
                            case 2  % NR dying, no live NR anywhere: only its E2 children (CU/DU)
                                children_all = find(topo_active.interfaces(p,:,1));
                                active_nodes(children_all) = false;
                            case 3  % CU dying, no live CU anywhere: only its F1 children (DU)
                                children_all = find(topo_active.interfaces(p,:,4));
                                active_nodes(children_all) = false;
                            otherwise
                                % level 4 (DU) has no children -> nothing to do
                        end
                        continue;
                    end

                    switch lvl(p)
                        case 2  % a near-RT died → reparent its E2 children (CUs & DUs)
                            % IMPORTANT: discover children in current topo_active (topology evolves)
                            % Restrict to CU children only: every DU also directly
                            % linked to p via E2 always has a CU sibling under the
                            % same p (generate_topology.m's du2nr==cu2nr invariant),
                            % and that CU's branch below already retargets all its
                            % DU children as a side effect. Including DUs here too
                            % would reparent them a second, independent time with a
                            % different random newNR, leaving them linked to two
                            % Near-RTs at once instead of replacing the first link.
                            children = find(topo_active.interfaces(p,:,1) & (lvl==3).');
                            for c = children
                                newNR = live(randi(numel(live)));

                                % capture old E2 capacity (if any)
                                oldCap = topo_active.bw_threshold(p, c, 1);
                                if oldCap == 0
                                    oldCap = topo.bw_threshold(p, c, 1);
                                end

                                % remove old E2 link
                                topo_active.interfaces(p,   c,   1) = false;
                                topo_active.interfaces(c,   p,   1) = false;
                                % (σ will be rebuilt later)

                                % If c is a CU, retarget all its DUs' E2 to the same newNR
                                if lvl(c) == 3
                                    du_children = find(topo_active.interfaces(c,:,4));  % DUs under this CU via F1
                                    colNR = (lvl == 2);      % N×1  columns that are NR
                                    rowNR = (lvl == 2).';    % 1×N  rows that are NR
                                    for du = du_children(:)'
                                        % Clear old DU↔anyNR E2, then bind DU↔newNR E2
                                        topo_active.interfaces(:, du, 1) = topo_active.interfaces(:, du, 1) & ~colNR;
                                        topo_active.interfaces(du, :, 1) = topo_active.interfaces(du, :, 1) & ~rowNR;
                                        topo_active.interfaces(newNR, du, 1) = true;
                                        topo_active.interfaces(du, newNR, 1) = true;

                                        % Keep/restore bandwidth caps
                                        capDU = topo_active.bw_threshold(newNR, du, 1);
                                        if capDU == 0, capDU = topo.bw_threshold(newNR, du, 1); end
                                        topo_active.bw_threshold(newNR, du, 1) = capDU;
                                        topo_active.bw_threshold(du, newNR, 1) = capDU;
                                    end
                                end


                                % add new E2 link
                                topo_active.interfaces(newNR, c, 1) = true;
                                topo_active.interfaces(c,     newNR, 1) = true;

                                % set bandwidth limit for new link using the old link's cap
                                topo_active.bw_threshold(newNR, c, 1) = oldCap;
                                topo_active.bw_threshold(c, newNR, 1) = oldCap;
                            end

                        case 3  % a CU died → reparent its F1 children (DUs)
                            % IMPORTANT: discover children in current topo_active (not topo)
                            children = find(topo_active.interfaces(p,:,4));  % F1 neighbors

                            % Find p's *current* near-RT parent via E2
                            nr_mask  = topo_active.interfaces(:, p, 1);      % N×1 logical
                            nr_list  = find( nr_mask & (lvl == 2) );         % N×1 & N×1 → N×1

                            if isempty(nr_list)
                                nr = [];
                            else
                                assert(isscalar(nr_list), 'CU %d must have exactly one near-RT parent', p);
                                nr = nr_list(1);
                            end

                            for c = children
                                % Skip children that are already inactive: Option A
                                % (top of file) says a dead node's link fabric doesn't
                                % need preserving, and p's own upward link (E2 to nr)
                                % is left untouched by this case, so an already-dead
                                % c already has a complete, valid path up through p
                                % regardless — reparenting it here would only destroy
                                % its original link for no functional benefit (the
                                % post-condition invariant below only counts live
                                % DUs per live CU, so an inactive c never affects it
                                % either way).
                                if ~active_nodes(c), continue; end

                                % try to reparent under a sibling CU of the same near-RT
                                if ~isempty(nr)
                                    adj_cu_col = topo_active.interfaces(nr, :, 1).';  % N×1 (transpose)
                                    sibs = find( active_nodes & (lvl==3) & adj_cu_col );
                                    sibs(sibs==p) = [];
                                else
                                    sibs = [];
                                end

                                % capture old F1 capacity (if any)
                                oldCapF1 = topo_active.bw_threshold(p, c, 4);
                                if oldCapF1 == 0
                                    oldCapF1 = topo.bw_threshold(p, c, 4);
                                end
                                % capture old E2 capacity for DU↔NR (nr↔c)
                                if ~isempty(nr)
                                    oldCapE2 = topo_active.bw_threshold(nr, c, 1);
                                    if oldCapE2 == 0
                                        oldCapE2 = topo.bw_threshold(nr, c, 1);
                                    end
                                else
                                    oldCapE2 = 0;  % unused if no nr
                                end

                                if ~isempty(sibs)
                                    % ---------------- Case A: sibling CU exists under the same NR ----------------
                                    qcu = sibs(randi(numel(sibs)));

                                    % remove old F1
                                    topo_active.interfaces(p, c, 4) = false;
                                    topo_active.interfaces(c, p, 4) = false;
                                    % (σ will be rebuilt later)

                                    % add new F1
                                    topo_active.interfaces(qcu, c, 4) = true;
                                    topo_active.interfaces(c,   qcu, 4) = true;

                                    % set F1 bandwidth (use old link cap)
                                    topo_active.bw_threshold(qcu, c, 4) = oldCapF1;
                                    topo_active.bw_threshold(c, qcu, 4) = oldCapF1;

                                    % E2 (nr↔c) remains unchanged here
                                else
                                    % ---------------- Case B: no sibling CU under current NR ----------------
                                    liveNR = find(active_nodes & lvl==2);

                                    if isempty(liveNR)
                                        % -------- Case B1: No live near-RT anywhere → deactivate DU c --------
                                        active_nodes(c) = false;

                                        % Remove old F1 (p ↔ c)
                                        topo_active.interfaces(p, c, 4) = false;
                                        topo_active.interfaces(c, p, 4) = false;

                                        % Remove the *correct* E2: (nr ↔ c), if an NR exists
                                        if ~isempty(nr)
                                            topo_active.interfaces(nr, c, 1) = false;
                                            topo_active.interfaces(c,  nr, 1) = false;
                                        end
                                        continue;
                                    end

                                    % -------- Case B2: Pick a new near-RT and reparent E2 (nr ↔ c) --------
                                    newNR  = liveNR(randi(numel(liveNR)));

                                    % Remove old E2 (nr ↔ c), if an NR exists
                                    if ~isempty(nr)
                                        topo_active.interfaces(nr, c, 1) = false;
                                        topo_active.interfaces(c,  nr, 1) = false;
                                    end

                                    % Add new E2 (newNR ↔ c) and copy old E2 capacity (fallback to topo)
                                    topo_active.interfaces(newNR, c, 1) = true;
                                    topo_active.interfaces(c,     newNR, 1) = true;
                                    capE2 = oldCapE2;
                                    if capE2 == 0
                                        capE2 = topo.bw_threshold(newNR, c, 1);
                                    end
                                    topo_active.bw_threshold(newNR, c, 1) = capE2;
                                    topo_active.bw_threshold(c, newNR, 1) = capE2;

                                    % --- then reparent F1 under some CU of newNR ---
                                    adj_cu2_col = topo_active.interfaces(newNR, :, 1).';   % N×1
                                    cus2        = find( active_nodes & (lvl==3) & adj_cu2_col );
                                    if isempty(cus2)
                                        % If no CU exists under newNR, deactivate DU c
                                        active_nodes(c) = false;
                                        % Remove the E2 we just added to keep things consistent
                                        topo_active.interfaces(newNR, c, 1) = false;
                                        topo_active.interfaces(c,     newNR, 1) = false;
                                        continue;
                                    end

                                    qcu2 = cus2(randi(numel(cus2)));

                                    % remove old F1 (p ↔ c)
                                    topo_active.interfaces(p,   c,   4) = false;
                                    topo_active.interfaces(c,   p,   4) = false;

                                    % add new F1 (qcu2 ↔ c)
                                    topo_active.interfaces(qcu2, c, 4) = true;
                                    topo_active.interfaces(c,   qcu2, 4) = true;
                                    topo_active.bw_threshold(qcu2, c, 4) = oldCapF1;
                                    topo_active.bw_threshold(c, qcu2, 4) = oldCapF1;
                                end
                            end

                        otherwise
                            % level 4 (DU) has no children → nothing to do
                    end
                end
            end

        otherwise
            error('Mode must be "cascade" or "reparent".');
    end

    % Note: we intentionally leave cpu_threshold, init_cpu_values, and
    % any interfaces of inactive nodes untouched, so they can be reactivated
    % in future runs without losing their original parameters.
    %
    % If you ever want to hard-zero all links of inactive nodes (stronger masking),
    % do it here by clearing topo_active.interfaces(i,:,:), topo_active.interfaces(:,i,:)
    % where ~active_nodes(i). σ will be built from interfaces anyway.



    % ======================== Post-condition: connectivity =========================
    % We try to guarantee:
    % • Each live Near-RT has ≥1 CU over E2  (when #liveCU ≥ #liveNR)
    % • Each live CU      has ≥1 DU over F1  (when #liveDU ≥ #liveCU)
    %
    % If violated and there are donors (parents with >1 children), we minimally reassign
    % one child to each starved parent. If not repairable, we just warn.

    lvl    = topo_active.level(:);
    liveNR = find(active_nodes & (lvl==2));
    liveCU = find(active_nodes & (lvl==3));
    liveDU = find(active_nodes & (lvl==4));

    % --- helper: get counts on current fabric ---
    E2 = topo_active.interfaces(:,:,1);   % Near-RT <-> {CU,DU} (we only use NR<->CU here)
    F1 = topo_active.interfaces(:,:,4);   % CU <-> DU

    % Degrees (children per parent)
    nr_has_cu = sum(E2(liveNR, liveCU), 2);           % per Near-RT, how many CU children
    cu_has_du = sum(F1(liveCU, liveDU), 2);           % per CU,      how many DU children

    % ---------- 1) Near-RT with no CU children ----------
    if numel(liveCU) >= numel(liveNR)
        starvingNR_idx = find(nr_has_cu == 0);
        if ~isempty(starvingNR_idx)
            % donors = Near-RTs with >1 CU children
            donorNR_idx = find(nr_has_cu > 1);

            for s = starvingNR_idx(:)'
                if isempty(donorNR_idx), break; end
                % pick a donor Near-RT
                d = donorNR_idx(1);
                nr_starved = liveNR(s);
                nr_donor   = liveNR(d);

                % pick one CU child from donor to move
                cu_children = liveCU( find(E2(nr_donor, liveCU)) );
                % keep donor with ≥1 CU → only move if donor has >=2
                if numel(cu_children) < 2
                    donorNR_idx(1) = [];   % no longer a donor
                    continue
                end
                cu_move = cu_children(1);

                % --- reassign E2: remove donor link, add starved link ---
                topo_active.interfaces(nr_donor,  cu_move, 1) = false;
                topo_active.interfaces(cu_move,   nr_donor, 1) = false;

                topo_active.interfaces(nr_starved, cu_move, 1) = true;
                topo_active.interfaces(cu_move,    nr_starved,1) = true;

                % copy/bind BW cap (prefer old cap; fall back to default)
                capOld = topo_active.bw_threshold(nr_donor, cu_move, 1);
                if capOld == 0, capOld = topo.bw_threshold(nr_starved, cu_move, 1); end
                topo_active.bw_threshold(nr_starved, cu_move, 1) = capOld;
                topo_active.bw_threshold(cu_move,    nr_starved,1) = capOld;

                % Also retarget E2 for all DUs under this CU so their DU→NR link matches CU's NR
                du_children = liveDU( find(F1(cu_move, liveDU)) );

                % ***** FIX (2025-09-11): correct mask shapes for clearing NR links *****
                colNR = (lvl==2);          % N×1  (columns that are NR)
                rowNR = (lvl == 2).';      % 1×N  (rows that are NR)

                for du = du_children(:)'
                    % remove any old E2 (old NR ↔ DU), then wire to the new NR
                    topo_active.interfaces(:, du, 1) = topo_active.interfaces(:, du, 1) & ~colNR;
                    topo_active.interfaces(du, :, 1) = topo_active.interfaces(du, :, 1) & ~rowNR;

                    topo_active.interfaces(nr_starved, du, 1) = true;
                    topo_active.interfaces(du, nr_starved, 1) = true;

                    capDU = topo_active.bw_threshold(nr_starved, du, 1);
                    if capDU == 0, capDU = topo.bw_threshold(nr_starved, du, 1); end
                    topo_active.bw_threshold(nr_starved, du, 1) = capDU;
                    topo_active.bw_threshold(du, nr_starved, 1) = capDU;
                end

                % ***** FIX (2025-09-11): refresh snapshots after fabric change *****
                E2 = topo_active.interfaces(:,:,1);
                F1 = topo_active.interfaces(:,:,4);

                % update working degrees (local counters)
                nr_has_cu(s) = nr_has_cu(s) + 1;
                nr_has_cu(d) = nr_has_cu(d) - 1;

                if nr_has_cu(d) <= 1
                    donorNR_idx(1) = [];  % donor no longer has >1
                end
            end

            % Final check (warn if still starved and not repairable)
            if any(nr_has_cu==0)
                starved = liveNR(nr_has_cu==0);
                warning('select_active_nodes:NRNoCU', ...
                    'Near-RT with no CU children after repair (counts insufficient): %s', mat2str(starved'));
            end
        end
    elseif any(nr_has_cu == 0)
        % Not enough live CUs to guarantee ≥1 per live NR — repair not attempted,
        % but still worth surfacing (generate_topology.m warns in the analogous
        % case; this file previously didn't).
        starved = liveNR(nr_has_cu == 0);
        warning('select_active_nodes:NRNoCU', ...
            'Near-RT with no CU children (insufficient live CUs to repair): %s', mat2str(starved'));
    end

    % ---------- 2) CU with no DU children ----------
    if numel(liveDU) >= numel(liveCU)
        starvingCU_idx = find(cu_has_du == 0);
        if ~isempty(starvingCU_idx)
            donorCU_idx = find(cu_has_du > 1);

            for s = starvingCU_idx(:)'
                if isempty(donorCU_idx), break; end
                cu_starved = liveCU(s);

                % prefer a donor CU under the same Near-RT (keeps DU↔NR E2 stable)
                % find starved CU's NR parent
                nr_parent = find(topo_active.interfaces(:, cu_starved, 1) & (lvl==2));
                if isempty(nr_parent) || numel(nr_parent) ~= 1
                    % fallback: any donor
                    d = donorCU_idx(1);
                else
                    % donors that share this NR
                    sib_mask   = topo_active.interfaces(nr_parent, liveCU, 1);
                    sib_donors = find( (sib_mask(:)') & (cu_has_du(:)'>1) );
                    if isempty(sib_donors)
                        d = donorCU_idx(1);
                    else
                        d = sib_donors(1);
                    end
                end
                cu_donor = liveCU(d);

                % move one DU child from donor to starved
                du_children = liveDU( find(F1(cu_donor, liveDU)) );
                if numel(du_children) < 2
                    donorCU_idx(1) = [];
                    continue
                end
                du_move = du_children(1);

                % reassign F1: donor↔du off, starved↔du on
                topo_active.interfaces(cu_donor,  du_move, 4) = false;
                topo_active.interfaces(du_move,   cu_donor, 4) = false;
                topo_active.interfaces(cu_starved, du_move, 4) = true;
                topo_active.interfaces(du_move,    cu_starved,4) = true;

                capF1 = topo_active.bw_threshold(cu_donor, du_move, 4);
                if capF1 == 0, capF1 = topo.bw_threshold(cu_starved, du_move, 4); end
                topo_active.bw_threshold(cu_starved, du_move, 4) = capF1;
                topo_active.bw_threshold(du_move,    cu_starved,4) = capF1;

                % ensure DU→NR E2 matches DU's new CU's NR
                nr_new = find(topo_active.interfaces(:, cu_starved, 1) & (lvl==2));
                if ~isempty(nr_new)
                    % ***** FIX (2025-09-11): correct mask shapes for clearing NR links *****
                    colNR = (lvl==2);          % N×1  (columns that are NR)
                    rowNR = (lvl == 2).';      % 1×N  (rows that are NR)    

                    topo_active.interfaces(:, du_move, 1) = topo_active.interfaces(:, du_move, 1) & ~colNR;
                    topo_active.interfaces(du_move, :, 1) = topo_active.interfaces(du_move, :, 1) & ~rowNR;

                    topo_active.interfaces(nr_new, du_move, 1) = true;
                    topo_active.interfaces(du_move, nr_new, 1) = true;

                    capE2 = topo_active.bw_threshold(nr_new, du_move, 1);
                    if capE2 == 0, capE2 = topo.bw_threshold(nr_new, du_move, 1); end
                    topo_active.bw_threshold(nr_new, du_move, 1) = capE2;
                    topo_active.bw_threshold(du_move, nr_new, 1) = capE2;
                end

                % ***** FIX (2025-09-11): refresh snapshots after fabric change *****
                F1 = topo_active.interfaces(:,:,4);
                E2 = topo_active.interfaces(:,:,1);

                % update working degrees
                cu_has_du(s) = cu_has_du(s) + 1;
                cu_has_du(d) = cu_has_du(d) - 1;
                if cu_has_du(d) <= 1
                    donorCU_idx(1) = [];
                end
            end

            if any(cu_has_du==0)
                starved = liveCU(cu_has_du==0);
                warning('select_active_nodes:CUNoDU', ...
                    'CU with no DU children after repair (counts insufficient): %s', mat2str(starved'));
            end
        end
    elseif any(cu_has_du == 0)
        % Not enough live DUs to guarantee ≥1 per live CU — repair not attempted,
        % but still worth surfacing, same reasoning as the Near-RT/CU case above.
        starved = liveCU(cu_has_du == 0);
        warning('select_active_nodes:CUNoDU', ...
            'CU with no DU children (insufficient live DUs to repair): %s', mat2str(starved'));
    end


    % ====================== Single-pass σ rebuild  ======================
    topo_active = rebuild_sigma_kpi_from_interfaces(topo_active);

    % ------------------------- Sanity checks on σ -------------------------
    % 1) σ dims must match N×N×J×D×N
    assert(isequal(size(topo_active.sigma), [topo_active.N, topo_active.N, size(topo_active.interfaces,3), topo_active.D, topo_active.N]), ...
        'σ dims mismatch after rebuild.');

    % 2) σ only where adjacency exists (no σ on non-existent links)
    adjOK = false(size(topo_active.sigma));
    for j = 1:size(topo_active.interfaces,3)
        A = topo_active.interfaces(:,:,j);
        adjOK(:,:,j,:,:) = repmat(A, 1, 1, 1, topo_active.D, topo_active.N);
    end
    assert(~any(topo_active.sigma & ~adjOK, 'all'), 'σ has entries on non-existent links.');
end


% =========================================================================
% Helper: rebuild σ from interfaces + KPI-only direction policy
%   • A1: none — no KPI diet in the current model design originates over A1
%   • O1: {Near-RT, CU, DU} → Non-RT
%   • E2: {CU, DU} → Near-RT
%   • F1: DU → CU
% For each allowed u→v, and for all sources d with source_nodes(d)==u:
%     sigma(u,v,j,d,v) = true
% =========================================================================
function topo = rebuild_sigma_kpi_from_interfaces(topo)
    N = topo.N;
    D = topo.D;
    J = size(topo.interfaces,3);
    lvl = topo.level(:).';

    % Ensure fields exist (safe defaults already set by caller, but guard)
    if ~isfield(topo,'source_nodes') || isempty(topo.source_nodes)
        topo.source_nodes = 1:N;
        topo.D = N; D = N;
    end

    % Reset σ
    topo.sigma = false(N, N, J, D, N);

    % Precompute sources per node u
    sourcesAtNode = cell(N,1);
    for u = 1:N
        sourcesAtNode{u} = find(topo.source_nodes == u);   % list of d
    end

    % Interface indices (documentation-friendly)
    jE2 = 1; jA1 = 2; jO1 = 3; jF1 = 4;

    % Walk all directed adjacencies and apply policy
    for j = 1:J
        A = topo.interfaces(:,:,j);   % logical N×N
        if ~any(A,'all'), continue; end

        [uList, vList] = find(A);
        for idx = 1:numel(uList)
            u = uList(idx); v = vList(idx);
            Lu = lvl(u); Lv = lvl(v);

            % Apply KPI-only direction policy
            allowed = false;

            switch j
                case jA1
                    % A1: no σ entries. No KPI diet in the current model design
                    % originates over A1 (the interface-routing mask used
                    % downstream leaves A1 unused).
                    allowed = false;

                case jO1
                    % O1: {Near-RT, CU, DU} -> Non-RT
                    allowed = (Lv==1) && ismember(Lu, [2 3 4]);

                case jE2
                    % E2: {CU, DU} -> Near-RT
                    allowed = ismember(Lu, [3 4]) && (Lv==2);

                case jF1
                    % F1: DU -> CU
                    allowed = (Lu==4) && (Lv==3);

                otherwise
                    allowed = false;
            end

            if ~allowed, continue; end

            dlist = sourcesAtNode{u};
            if isempty(dlist), continue; end

            % One-hop KPI path: host index equals the immediate neighbor v
            topo.sigma(u, v, j, dlist, v) = true;
        end
    end
end
