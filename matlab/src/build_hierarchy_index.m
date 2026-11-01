function H = build_hierarchy_index(topo)
%BUILD_HIERARCHY_INDEX
%  Precompute CU↔DU↔near-RT relationships from the FULL topology.
%  Assumes the conventions:
%    j=1: E2 (near-RT <-> CU and near-RT <-> DU)
%    j=4: F1 (CU <-> DU)
%
%  NO "active" filtering here. This is intentionally built from the
%  original, full topology so scoping/solver can (re)activate nodes.
%
%
%  ENFORCEMENT:
%    • Exactly one Non-RT node is required (level==1). We assert this and
%      expose it as a scalar ID in H.levelIndices.nonrt.
%
%  Outputs:
%    H.levelIndices.nonrt  – scalar index (level==1)
%    H.levelIndices.nr     – vector of near-RT node ids (level==2)
%    H.levelIndices.cu     – vector of CU node ids (level==3)
%    H.levelIndices.du     – vector of DU node ids (level==4)
%
%    H.cu_of_du(du)        – CU id that DU is attached to (via F1)
%    H.nr_of_cu(cu)        – near-RT id that CU is attached to (via E2)
%    H.nr_of_du(du)        – near-RT id for that DU (via E2 or via its CU)
%
%    H.DUs_in_CU{cu}       – DU ids under that CU
%    H.CUs_in_NR{nr}       – CU ids under that near-RT
%    H.DUs_in_NR{nr}       – DU ids under that near-RT
%
%  Notes:
%   - Robust to multiple links; if several exist, picks the first.
%   - If a mapping is missing, sets 0 (unknown), and buckets reflect what
%     can be derived.
%
%  Implementation notes:
%   • Buckets (cell arrays) are sized to N (NOT to the count of CUs/NRs).
%     We index them with absolute node IDs (1..N). This prevents "Index
%     exceeds number of elements" when node IDs are larger than the count
%     of nodes at that level.



    % ------------- Light validation -------------
    assert(isfield(topo,'N') && isscalar(topo.N), 'topo.N must exist and be a scalar.');
    assert(isfield(topo,'level') && isnumeric(topo.level), 'topo.level must exist and be numeric.');
    N = topo.N;
    lvl = topo.level(:);
    assert(numel(lvl)==N, 'topo.level must have N elements.');

    assert(isfield(topo,'interfaces'), 'topo.interfaces is required.');
    sz = size(topo.interfaces);
    assert(numel(sz)>=3 && sz(1)==N && sz(2)==N, ...
        'topo.interfaces must be N×N×J.');
    J = sz(3);
    E2 = 1; F1 = 4;
    assert(J>=max(E2,F1), 'interfaces third dimension J must be ≥ 4.');

    assert(all(ismember(lvl, 1:4)), 'topo.level must contain only 1..4.');

    % Enforce exactly one Non-RT node (level==1)
    nonrt_idx = find(lvl == 1);
    assert(isscalar(nonrt_idx), ...
        'Expected exactly one Non-RT node (level==1); found %d.', numel(nonrt_idx));
    nonrt_idx = nonrt_idx(1);  % scalar


    % Optional: tolerate numeric or logical interfaces; cast to logical mask locally
    interfaces = topo.interfaces ~= 0;

    % Single-NR friendly (works for any # of NRs, including exactly one)
    % Small mask helpers (micro-optimization; does not change semantics)
    isNR  = (lvl==2);
    isCU  = (lvl==3);
    isDU  = (lvl==4);

    % ------------- Level indices -------------
    H.levelIndices.nonrt = nonrt_idx;
    H.levelIndices.nr    = find(isNR).';
    H.levelIndices.cu    = find(isCU).';
    H.levelIndices.du    = find(isDU).';

    % ------------- Maps (length N; 0 means "unknown") -------------
    H.cu_of_du = zeros(1,N);
    H.nr_of_cu = zeros(1,N);
    H.nr_of_du = zeros(1,N);

    % -------- F1: CU <-> DU (map each DU → its CU) --------
    % For speed, precompute a DU-column mask of F1 and scan only DU columns.
    F1slice = interfaces(:,:,F1);
    for du = H.levelIndices.du
        links = find(F1slice(:,du));          % all neighbors of DU via F1
        cu_links = links(isCU(links));        % keep only CU neighbors
        if ~isempty(cu_links)
            H.cu_of_du(du) = cu_links(1);     % pick first if multiple
        end
    end

    % -------- E2: near-RT <-> CU (map each CU → its NR) --------
    E2slice = interfaces(:,:,E2);
    for cu = H.levelIndices.cu
        links = find(E2slice(:,cu));          % all neighbors of CU via E2
        nr_links = links(isNR(links));        % keep only NR neighbors
        if ~isempty(nr_links)
            H.nr_of_cu(cu) = nr_links(1);     % pick first if multiple
        end
    end

    % -------- E2: near-RT <-> DU OR infer via CU (map each DU → its NR) --------
    for du = H.levelIndices.du
        links = find(E2slice(:,du));          % all neighbors of DU via E2
        nr_links = links(isNR(links));
        if ~isempty(nr_links)
            H.nr_of_du(du) = nr_links(1);
        else
            cu = H.cu_of_du(du);
            if cu>0
                H.nr_of_du(du) = H.nr_of_cu(cu);  % may still be 0 if unknown
            end
        end
    end

    % ------------- Buckets (cells indexed by ABSOLUTE NODE ID 1..N) -------------
    % IMPORTANT FIX: allocate 1×N (not 1×#CUs or 1×#NRs)
    H.DUs_in_CU = cell(1,N);
    for cu = H.levelIndices.cu
        dus = find(F1slice(cu,:));           % neighbors of CU via F1 (row)
        dus = dus(isDU(dus));                % keep only DU nodes
        H.DUs_in_CU{cu} = dus;
    end

    H.CUs_in_NR = cell(1,N);
    for nr = H.levelIndices.nr
        cus = find(E2slice(nr,:));           % neighbors of NR via E2 (row)
        cus = cus(isCU(cus));                % keep only CU nodes
        H.CUs_in_NR{nr} = cus;
    end

    H.DUs_in_NR = cell(1,N);
    for nr = H.levelIndices.nr
        % DUs attached directly via E2
        dus_via_e2 = find(E2slice(nr,:));
        dus_via_e2 = dus_via_e2(isDU(dus_via_e2));

        % Union with all DUs under CUs in this NR
        cus = H.CUs_in_NR{nr};
        dus_union = dus_via_e2;
        for cu = reshape(cus,1,[])
            % Guard is mostly redundant now that buckets are 1×N, but keep it defensive
            if cu>=1 && cu<=N && ~isempty(H.DUs_in_CU{cu})
                dus_union = union(dus_union, H.DUs_in_CU{cu});
            end
        end
        H.DUs_in_NR{nr} = dus_union;
    end
end
