function sol = solve_milp_highspy( ...
        topo, org, requests, ...
        data_rate_values, omega, kpi_need, ...
        accuracy_sign, f1_score_sign, ...   
        accuracy_perf_weight , f1_perf_weight , ... 
        accuracy_values, f1_score_values, ...
        latency_values, cpu_consump_values, ...
        sec_coverage_avail, active_nodes, max_models_per_node, objective_weights, ...        
        omega_avail, kpi_ifc_mask, solver_python)
    %SOLVE_MILP_HIGHSPY  solve_milp.m with its solve step done by HiGHS through highspy.
    %
    %   Fork of solve_milp.m. The model build (sections 1 to 6) and the outputs
    %   are the same. Section 7 hands the model to highs_solve.py (in this folder) through system()
    %   instead of calling intlinprog. The stopping rule is intlinprog's in R2025b: mip_rel_gap 1e-4
    %   (RelativeGapTolerance), mip_abs_gap 1e-6 (AbsoluteGapTolerance), time_limit 7200 s (MaxTime),
    %   mip_max_nodes 1e7 (MaxNodes). The feasibility tolerances are HiGHS's own defaults, set
    %   explicitly: primal_feasibility_tolerance 1e-7, mip_feasibility_tolerance 1e-6. A looser
    %   mip_feasibility_tolerance (1e-5) let HiGHS accept request thresholds missed by a few 1e-6.
    %   One thread.
    %   Why: intlinprog's bundled HiGHS 1.7.1 returned non-optimal solutions marked optimal on some
    %   models of this formulation. HiGHS 1.12, called directly, returned the optimum on every such
    %   model checked.
    %
    %   Extra input: solver_python, the Python executable with NumPy and highspy. It is required (no
    %   default, no environment variable). A failed Python call stops with an error; there is no
    %   fallback to intlinprog.
    %   Extra outputs: sol.solver ("highspy"), sol.solver_version (for example "1.12.0"),
    %   sol.solver_run_time (HiGHS's own clock; sol.solve_time also counts the Python start-up and
    %   the file transfer) and sol.mip_nodes.
    %   Keep sections 1 to 6 in sync with solve_milp.m. The header below is solve_milp.m's.
    %
    %SOLVE_ORAN_MILP  O-RAN AD placement via MILP (single-selector) + node-activation z(n)
    %
    % ***** Inputs*****
    %   topo                – struct with fields
    %                           .N
    %                           .sigma (N×N×J×D×N)  [nd, ndd, j, d, host]
    %                           .bw_threshold (N×N×J)
    %                           .cpu_threshold (N×1)
    %                           .init_cpu_values (N×1)
    %   org                 – struct with fields
    %                           .latency_threshold (N×1)
    %                           .accuracy_threshold (N×1)
    %                           .f1_threshold (N×1)
    %   requests            – struct with fields
    %                           .value (R×1)
    %                           .lat_threshold (R×N)
    %                           .acc_threshold (R×N)
    %                           .f1_threshold  (R×N)
    %   data_rate_values    – M×K  (rate per model per KPI)
    %   omega               – K×D  (KPI-to-source mapping)
    %   kpi_need            – M×K logical; 1 if model m requires KPI k
    %   accuracy_sign       – scalar in {+1,-1}
    %   f1_score_sign       – scalar in {+1,-1}
    %   accuracy_perf_weight – scalar weight within the performance term
    %   f1_perf_weight      – scalar weight within the performance term
    %   accuracy_values     – M×1
    %   f1_score_values     – M×1
    %   latency_values      – M×N       (latency if model m hosted at node host)
    %   cpu_consump_values  – M×1
    %   sec_coverage_avail  – M×N×N     (1 if model m at host covers node n)
    %   active_nodes        – N×1 binary
    %   max_models_per_node - N×1 model limit for each node
    %   objective_weights   – [w_y; w_perf; w_cpu]
    %   omega_avail         – D×N logical; 1 if source d is allowed to send KPIs to host n
    %   kpi_ifc_mask     -  K×J logical; which KPIs ride each interface j
    %
    %
    %
    % ***** Decision variables *****
    %   X(m,host) ∈ {0,1}        model m placed on host
    %   z(host)    ∈ {0,1}        orchestrator activates an otherwise inactive host
    %   y(r)       ∈ {0,1}        request r satisfied
    %   alpha(m,host,n) ∈ {0,1}   model m at host covers node n (link to X and coverage)
    %   beta(m,host,n)  ∈ {0,1}   selected (effective) provider for node n (exactly one)
    %   lambda_accuracy(n) ∈ [0,1]
    %   lambda_f1(n)       ∈ [0,1]
    %   selected_latency(n) ≥ 0
    %
    % ***** Objective *****
    %   maximize  w_y * Σ_r y(r)*value(r)
    %          +  w_perf * Σ_n (sA*wA*λA(n) + sF*wF*λF(n))
    %          -  w_cpu * [ Σ_host Σ_m Σ_covered cpu(m)*β(m,host,covered)  +  Σ_host init_cpu(host)*(1-a(host))*z(host) ]
    %   (CPU cost scales with how many nodes a deployment is actually assigned
    %    to cover, not with deployment alone — charged via β, not X.)
    %   (We minimize -objective in intlinprog.)
    %
    % ***** Constraints (high level) *****
    %   (A) Placement gating:            X(m,host) ≤ a(host) + z(host)
    %   (B) No-ghost activations:        z(host) ≤ Σ_m X(m,host)
    %   (C) Model-cap per host:          Σ_m X(m,host) ≤ Q(host)*(a(host)+z(host))
    %   (D) α-linkage:                   α ≥ X*sec,  α ≤ X,  α ≤ sec
    %   (E) Coverage ≥1 per covered n:   Σ_{host,m} α(m,host,n) ≥ 1
    %   (F) β-linkage & sum-β=1 per n:   β ≤ α  and  Σ_{host,m} β(m,host,n)=1
    %   (G) λ,ℓ equalities from β:       λA, λF, selected_latency as β-weighted sums
    %   (H) Per-request thresholds:      accuracy & F1 & latency (your current form)
    %   (I) CPU capacity:                Σ_m Σ_covered cpu(m)*β(m,host,covered) + init*(1-a)z ≤ cpu_threshold
    %   (J) Bandwidth:                   charged only for streams from nodes a deployment
    %                                     is actually assigned (β) to cover, not merely
    %                                     eligible-but-unassigned hosts (X/sig_eff)
    %   (K) Deployment-usage linkage:    X(m,host) ≤ Σ_n β(m,host,n) — a model deployed
    %                                     but never selected as any node's provider is
    %                                     itself an unnecessary deployment
    %
    % Inputs (differences vs. previous):
    %   - active_nodes (N×1) is the baseline activity a(n)∈{0,1}
    %   - max_models_per_node (N×1) is Q(n) (future-proof; set all-ones for ≤1 policy)
    %
    % Output adds:
    %   sol.z_bin (N×1)
    % ------------------------------------------------------------------------------

    %% 1) Dimensions & basic checks
    %----------------------------------------------------------------------
    if nargin < 21 || isempty(solver_python)
        error('solve_milp_highspy:python', ...
            'solver_python (the Python executable with NumPy and highspy) is required.');
    end
    solver_python = char(solver_python);
    if ~isfile(solver_python)
        error('solve_milp_highspy:python', 'Python executable not found: %s', solver_python);
    end

    M = numel(accuracy_values);
    N = topo.N;
    R = numel(requests.value);
    J = size(topo.bw_threshold,3);
    D = size(omega,2);

    assert(all(size(active_nodes)==[N,1]), 'active_nodes must be N×1');
    assert(all(size(max_models_per_node)==[N,1]), 'max_models_per_node must be N×1');
    assert(all(active_nodes==0 | active_nodes==1), 'active_nodes must be binary');


    % Latency normalization
    % LAT_SCALE = 1000;
    LAT_SCALE = 1;

    latency_values_scaled = latency_values / LAT_SCALE;
    org_lat_scaled        = org.latency_threshold / LAT_SCALE;
    req_lat_scaled        = requests.lat_threshold / LAT_SCALE;

    % §5.9's β-gated bandwidth build indexes T(m,d,host) and beta_idx(m,host,covered)
    % with the same linear layout, which only lines up when every source is a
    % node (D==N) — true throughout this codebase (each source d sits at node d),
    % but asserted here so a violation fails loudly instead of silently
    % miscomputing bandwidth coefficients.
    assert(D == N, 'solve_milp: bandwidth β-gating requires D==N (every source must be a node); got D=%d, N=%d.', D, N);


    nX      = M*N;
    nAlpha  = M*N*N;
    nBeta   = nAlpha;
    nz      = N;        % << NEW: z(host)
    ny      = R;
    nLamAcc = N;
    nLamF1  = N;
    nSelLat = N;        % selected latency

    % total variables
    nVar = nX + nAlpha + nBeta + ny + nz + nLamAcc + nLamF1 + nSelLat;

    %% 2) Index mapping into x vector  (flatten order = m fast, then covered n, then host)
    %----------------------------------------------------------------------
    i = 0;
    X_idx      = (1:nX)          + i; i = i + nX;
    alpha_idx  = (1:nAlpha)      + i; i = i + nAlpha;
    beta_idx   = (1:nBeta)       + i; i = i + nBeta;
    y_idx      = (1:ny)          + i; i = i + ny;
    z_idx      = (1:nz)          + i; i = i + nz;           % << NEW
    lamA_idx   = (1:nLamAcc)     + i; i = i + nLamAcc;
    lamF_idx   = (1:nLamF1)      + i; i = i + nLamF1;
    lat_idx    = (1:nSelLat)     + i; i = i + nSelLat;

    assert(i == nVar, 'Indexing mismatch in variable packing.');

    %% 3) Objective vector f  (maximize → minimize -f)
    %----------------------------------------------------------------------
    f = zeros(nVar,1);

    % 3.1 — request satisfaction reward
    f(y_idx) = objective_weights(1) * requests.value;

    % 3.2 — node-level performance via lambdas (signs allow <= or >=)
    f(lamA_idx) = f(lamA_idx) + objective_weights(2) * (accuracy_perf_weight) * (accuracy_sign)   * ones(N,1);
    f(lamF_idx) = f(lamF_idx) + objective_weights(2) * (f1_perf_weight)       * (f1_score_sign)  * ones(N,1);

    % 3.3 — CPU penalty (β-scaled — Eq.17/Eq.24a: cost tracks how many nodes a
    %       deployment is actually assigned to cover, not just deployment itself):
    %       Σ_host Σ_m Σ_covered cpu(m)*β(m,host,covered)  +  Σ_host init(host)*(1-a(host))*z(host)
    %       (init term unchanged — charged once via z only.)
    cpu_cost_beta = repmat(cpu_consump_values(:), N*N, 1);   % beta_idx cycles m fastest, so this tiles cleanly
    f(beta_idx) = f(beta_idx) - objective_weights(3)*cpu_cost_beta;

    z_cost = topo.init_cpu_values(:) .* (1 - active_nodes(:));
    f(z_idx) = f(z_idx) - objective_weights(3)*z_cost;

    % convert to minimization
    f = -f;

    %% 4) intlinprog domains
    %----------------------------------------------------------------------
    intcon = [X_idx, alpha_idx, beta_idx, y_idx, z_idx];   % binaries (z is binary)
    lb     = zeros(nVar,1);
    ub     = ones(nVar,1);

    % widen continuous bounds (λ and latency)
    ub(lamA_idx) = max(accuracy_values);
    ub(lamF_idx) = max(f1_score_values);
    ub(lat_idx) =  max(latency_values_scaled(:));

    lb(lamA_idx) = min(accuracy_values);
    lb(lamF_idx) = min(f1_score_values);
    lb(lat_idx) =  min(latency_values_scaled(:));


    % z bounds encode "avoid activating already-active nodes": 0 ≤ z ≤ 1 - a
    ub(z_idx) = 1 - active_nodes(:);

    % keep timing
    t_build = tic;

    %% 5) Build A*x ≤ b
    %----------------------------------------------------------------------
    % Row budget (conservative)
    %  + M*N            : placement gating (X ≤ a+z)
    %  + N              : no-ghost (z ≤ Σ X)
    %  + N              : model-cap Σ X ≤ Q*(a+z)
    %  + 3*nAlpha       : alpha linkage (≥ and two ≤)
    %  + N              : coverage requirement (∑ α ≥ 1 per covered)
    %  + nBeta          : selector linkage (β ≤ α)
    %  + M*N            : deployment-usage linkage (X ≤ Σ_n β)
    %  + 2*R*N          : security thresholds (acc,f1)
    %  + R*N            : latency thresholds
    %  + N              : CPU capacity
    %  + N^2*J          : bandwidth
    %  + 200            : margin
    maxRows = (M*N) + N + N + 3*nAlpha + N + nBeta + (M*N) + 2*R*N + R*N + N + N^2*J + 200;

    A = sparse(maxRows, nVar);
    b = zeros(maxRows,1);
    row = 0;
    meta = struct();
    timing = struct();

    %% 5.0 Placement gating:  X(m,host) ≤ a(host) + z(host)
    meta.gate_start = row+1;
    t_gate = tic;
    for host = 1:N
        for m = 1:M
            row = row + 1;
            A(row, X_idx((host-1)*M + m)) =  1;
            A(row, z_idx(host))           = -1;
            b(row)                        =  active_nodes(host);
        end
    end
    meta.gate_end = row;
    timing.gate = toc(t_gate);

    %% 5.1 No-ghost activations:  z(host) ≤ Σ_m X(m,host)
    meta.noghost_start = row+1;
    t_ghost = tic;
    for host = 1:N
        row = row + 1;
        A(row, z_idx(host)) = 1;
        base = (host-1)*M;
        for m = 1:M
            A(row, X_idx(base+m)) = -1;
        end
        b(row) = 0;
    end
    meta.noghost_end = row;
    timing.noghost = toc(t_ghost);

    %% 5.2 Model-cap per host:  Σ_m X(m,host) ≤ Q(host)*(a(host)+z(host))
    %     => Σ_m X - Q*z ≤ Q*a
    meta.model_cap_start = row+1;
    t_cap = tic;
    for host = 1:N
        row = row + 1;
        base = (host-1)*M;
        for m = 1:M, A(row, X_idx(base+m)) = 1; end
        A(row, z_idx(host)) = -max_models_per_node(host);
        b(row) = max_models_per_node(host) * active_nodes(host);
    end
    meta.model_cap_end = row;
    timing.model_cap = toc(t_cap);

    %% 5.3 α linkage: α ≥ X*sec, α ≤ X, α ≤ sec
    %     Vectorized: two lookup arrays built once (secFlat, xMapFlat), then
    %     three flat triplet blocks (one per inequality) via sparse(), instead
    %     of 3*M*N² scalar A(row,...) assignments. Reordered from
    %     interleaved-per-triple to three contiguous blocks (all A's, then
    %     all B's, then all C's) -- nothing downstream reads specific row
    %     order within this range, only set membership (sol.binding.cover),
    %     so this reordering is free.
    meta.cover_start = row+1;
    t_alpha_cov = tic;

    % secFlat(ai) = sec_coverage_avail(m,host,n) for the (host,n,m) triple ai
    % indexes. sec_coverage_avail is stored (m,host,covered) but ai's own
    % enumeration wants (m,covered,host) -- permute dims 2/3 before
    % flattening (same fix already used for the beta-indexed CPU/BW work).
    secFlat = reshape(permute(sec_coverage_avail, [1,3,2]), nAlpha, 1);

    % xMapFlat(ai) = the X_idx LOCAL slot (host-1)*M+m for that ai's
    % (m,host) -- independent of n, built over (m,host) only and broadcast
    % across the covered-node dimension.
    Xbase = reshape(1:nX, [M, N]);                              % (m,host)
    xMapFlat = reshape(repmat(reshape(Xbase,[M,1,N]),[1,N,1]), nAlpha, 1);

    alphaCol = alpha_idx(:);                        % nAlpha×1 -- (:) always a column
    xCol     = reshape(X_idx(xMapFlat), [], 1);     % force column (X_idx indexing risk)
    idxAi    = (1:nAlpha)';

    % Block A: -α + sec·X ≤ 0
    offA = meta.cover_start;
    A(offA:offA+nAlpha-1, :) = sparse([idxAi; idxAi], [alphaCol; xCol], ...
        [-ones(nAlpha,1); secFlat], nAlpha, nVar);
    b(offA:offA+nAlpha-1) = 0;

    % Block B: α - X ≤ 0
    offB = offA + nAlpha;
    A(offB:offB+nAlpha-1, :) = sparse([idxAi; idxAi], [alphaCol; xCol], ...
        [ones(nAlpha,1); -ones(nAlpha,1)], nAlpha, nVar);
    b(offB:offB+nAlpha-1) = 0;

    % Block C: α ≤ sec  (b = sec, single α coefficient, no X term)
    offC = offB + nAlpha;
    A(offC:offC+nAlpha-1, :) = sparse(idxAi, alphaCol, ones(nAlpha,1), nAlpha, nVar);
    b(offC:offC+nAlpha-1) = secFlat;

    row = offC + nAlpha - 1;
    meta.cover_end = row;
    timing.cover = toc(t_alpha_cov);

    %% 5.4 Coverage requirement ∑_{host,m} α(m,host,n) ≥ 1 (per covered n)
    %     Vectorized: alpha_idx's own flat order already matches ai's
    %     (m,covered,host) layout, so reshape(alpha_idx,[M,N,N]) directly
    %     recovers that array with no permute needed for the reshape itself.
    %     Permuting to bring "covered" last and reshaping to (M*N) x N then
    %     gives one column per covered node n, holding exactly the alpha_idx
    %     entries row n's old inner double loop used to visit -- all N rows
    %     built in one sparse() call instead of N*(M*N) scalar assignments.
    meta.reqcov_start = row+1;
    t_alpha_sum = tic;
    AI = reshape(alpha_idx, [M, N, N]);                % (m, covered, host)
    colsMat = reshape(permute(AI, [1,3,2]), M*N, N);   % (m,host) x covered
    Ir = repelem((1:N)', M*N);
    Jr = colsMat(:);
    Vr = -ones(nAlpha, 1);
    row = row + N;
    A(meta.reqcov_start:row, :) = sparse(Ir, Jr, Vr, N, nVar);
    b(meta.reqcov_start:row) = -1;
    meta.reqcov_end = row;
    timing.reqcov = toc(t_alpha_sum);

    %% 5.5 Selector linkage β ≤ α
    %     Vectorized: row r (relative to this block) is exactly ai=r --
    %     alpha_idx/beta_idx's own flat order already matches the
    %     (host,n,m) enumeration this constraint loops over, so no
    %     reshape/permute bookkeeping is needed, just the two index arrays
    %     directly, built into one sparse() call instead of nBeta scalar
    %     A(row,...) assignments (each a known-slow sparse-indexing op).
    meta.beta_start = row+1;
    t_beta_link = tic;
    Ib = [(1:nBeta)'; (1:nBeta)'];
    Jb = [beta_idx(:); alpha_idx(:)];
    Vb = [ones(nBeta,1); -ones(nBeta,1)];
    row = row + nBeta;
    A(meta.beta_start:row, :) = sparse(Ib, Jb, Vb, nBeta, nVar);
    b(meta.beta_start:row) = 0;
    meta.beta_end = row;
    timing.beta = toc(t_beta_link);

    %% 5.6 Deployment-usage linkage: X(m,host) ≤ Σ_n β(m,host,n)  (Eq.11)
    %     A model deployed but never selected as any node's coverage provider
    %     is itself an unnecessary deployment. β≤α≤X (§5.3/§5.5) already forces
    %     X up whenever β=1 somewhere for a pair; this closes the missing
    %     reverse direction — nothing previously forced X down when Σβ=0 for
    %     that pair, once CPU cost moved off X and onto β (§5.9).
    meta.xuse_start = row+1;
    t_xuse = tic;
    for host = 1:N
        hostBase = (host-1)*N*M;
        for m = 1:M
            row = row + 1;
            A(row, X_idx((host-1)*M + m)) = 1;
            A(row, beta_idx(hostBase+m : M : hostBase+m+(N-1)*M)) = -1;
            b(row) = 0;
        end
    end
    meta.xuse_end = row;
    timing.xuse = toc(t_xuse);

    %% 5.7 Security performance thresholds (per request), global signs (Eq. 14 form)
    meta.sec_start = row+1;
    t_sec_thres = tic;
    sa = accuracy_sign;  sf = f1_score_sign;
    for r=1:R
        for n=1:N
            deltaA = requests.acc_threshold(r,n) - org.accuracy_threshold(n);
            row = row+1;
            A(row, lamA_idx(n)) = -sa;
            A(row, y_idx(r))    =  sa*deltaA;
            b(row)              = -sa*org.accuracy_threshold(n);

            deltaF = requests.f1_threshold(r,n) - org.f1_threshold(n);
            row = row+1;
            A(row, lamF_idx(n)) = -sf;
            A(row, y_idx(r))    =  sf*deltaF;
            b(row)              = -sf*org.f1_threshold(n);
        end
    end
    meta.sec_end = row;
    timing.sec = toc(t_sec_thres);

    %% 5.8 Latency thresholds (Eq. 18): ℓ_sel(n) ≤ y*L_req + (1-y)*L_org
    meta.latreq_start = row+1;
    t_lat_thres = tic;
    for r = 1:R
        for n = 1:N
            thrDelta = req_lat_scaled(r,n) - org_lat_scaled(n);

            % De-noise tiny coefficients so presolve doesn’t see “almost-duplicate” rows
            if abs(thrDelta) < 1e-9, thrDelta = 0; end

            row = row + 1;                              
            A(row, lat_idx(n)) =  1;
            A(row, y_idx(r))   = -thrDelta;
            b(row)             =  org_lat_scaled(n);
        end
    end
    meta.latreq_end = row;
    timing.latr = toc(t_lat_thres);


    %% 5.9 CPU capacity per host (Eq.17 — β-scaled: cost tracks assigned coverage):
    %     Σ_m Σ_covered cpu(m)*β(m,host,covered) + init(host)*(1-a(host)) z(host) ≤ cpu_threshold(host)
    meta.cpu_start = row+1;
    t_cpu_cap = tic;
    cpu_cost_beta_row = repmat(cpu_consump_values(:), N, 1);   % one host's beta block, m fastest within each covered node
    for host=1:N
        row = row+1;
        base = (host-1)*N*M;
        A(row, beta_idx(base+1:base+N*M)) = cpu_cost_beta_row;
        A(row, z_idx(host)) = topo.init_cpu_values(host)*(1-active_nodes(host));
        b(row) = topo.cpu_threshold(host);
    end
    meta.cpu_end = row;
    timing.cpu = toc(t_cpu_cap);

    %% 5.10 Bandwidth constraints (Eq.18′ — per-interface; skip empty σ; gate on β, not X)
    meta.bw_start = row+1;
    t_bw_cap = tic;

    MK = (data_rate_values .* double(kpi_need));      % M×K (host-independent)

    % Triplet accumulators, one cell per (nd,ndd,j) — concatenated once after
    % the loop (cell2mat) and built into one sparse() call, instead of
    % incremental scalar A(row,...) assignment or repeated array growth.
    bwI_c = cell(N, N, J); bwJ_c = cell(N, N, J); bwV_c = cell(N, N, J);

    for nd = 1:N
        for ndd = 1:N
            for j = 1:J
                if ~any(topo.sigma(nd,ndd,j,:,:), 'all'), continue; end

                mask_j = double(kpi_ifc_mask(:,j)).';
                MK_j   = MK .* mask_j;                 % M×K (only KPIs that traverse j)
                B_j    = MK_j * omega;                 % M×D

                sig = reshape(topo.sigma(nd,ndd,j,:,:), [D, N]);  % D×N
                sig_eff = logical(sig) & logical(omega_avail);    % D×N

                % T(m,d,host) = B_j(m,d) * sig_eff(d,host); T(:) already matches
                % beta_idx's own linear order (host-major, then d, then m fastest — D==N).
                T = B_j .* reshape(sig_eff, [1, D, N]);

                row = row + 1;
                nzT = find(T(:));
                if ~isempty(nzT)
                    % reshape(...,[],1) forces a column regardless of whether
                    % beta_idx/T "is a vector" to MATLAB (indexing a vector
                    % preserves ITS orientation, not the index's) — needed for
                    % cell2mat below to concatenate cleanly.
                    bwI_c{nd,ndd,j} = repmat(row, numel(nzT), 1);
                    bwJ_c{nd,ndd,j} = reshape(beta_idx(nzT), [], 1);
                    bwV_c{nd,ndd,j} = reshape(T(nzT), [], 1);
                end
                b(row) = topo.bw_threshold(nd, ndd, j);
            end
        end
    end
    meta.bw_end = row;
    nRowsBW = meta.bw_end - meta.bw_start + 1;
    if nRowsBW > 0
        bwI = cell2mat(bwI_c(:));
        bwJ = cell2mat(bwJ_c(:));
        bwV = cell2mat(bwV_c(:));
        A(meta.bw_start:meta.bw_end, :) = sparse(bwI - meta.bw_start + 1, bwJ, bwV, nRowsBW, nVar);
    end
    timing.bw = toc(t_bw_cap);

    % Trim unused rows
    A = A(1:row,:);  b = b(1:row);

    %% 6) Equality constraints: sum β=1, λA/F, selected latency from β
    %----------------------------------------------------------------------
    Aeq = sparse(4*N, nVar);
    beq = zeros(4*N,1);
    timing_eq = struct();

    % Shared regrouping, reused by every β-summed equality block below:
    % beta_idx's own flat order groups by host first (m fastest, then
    % covered, then host -- see the analogous note in §5.4), so recover a
    % per-covered-node column layout once. Column n holds the M*N beta_idx
    % entries Σ_{host,m}β(m,host,n) sums over, in (m fastest, host slowest)
    % row order within the column -- so a value that depends only on m
    % (accuracy/F1) is just that M-length pattern tiled, no permute needed
    % for the value itself, only for this shared column layout.
    betaByN = reshape(permute(reshape(beta_idx, [M,N,N]), [1,3,2]), M*N, N);
    Jcol = betaByN(:);                    % nBeta×1
    Icol = repelem((1:N)', M*N);          % nBeta×1, relative row = covered node n

    % (i) sum β = 1 per covered node
    meta.eq_beta_sum_start = 1;
    t_beta_sum = tic;
    Aeq(1:N, :) = sparse(Icol, Jcol, ones(nBeta,1), N, nVar);
    beq(1:N) = 1;
    meta.eq_beta_sum_end = N;
    timing_eq.beta_sum = toc(t_beta_sum);

    % (ii) lambda_accuracy equality: λA(n) - Σβ·acc(m) = 0
    t_lam_acc_equality = tic;
    meta.eq_lamA_start = N+1;
    accBlock = repmat(-accuracy_values(:), N, 1);     % M*N×1, one column's value pattern
    Veq = repmat(accBlock, N, 1);                      % nBeta×1, tiled across N columns
    Aeq(N+1:2*N, :) = sparse([Icol; (1:N)'], [Jcol; lamA_idx(:)], [Veq; ones(N,1)], N, nVar);
    meta.eq_lamA_end = 2*N;
    timing_eq.lamA = toc(t_lam_acc_equality);

    % (iii) lambda_f1 equality: λF(n) - Σβ·f1(m) = 0
    t_lam_f1_equality = tic;
    meta.eq_lamF_start = 2*N+1;
    f1Block = repmat(-f1_score_values(:), N, 1);
    Veq = repmat(f1Block, N, 1);
    Aeq(2*N+1:3*N, :) = sparse([Icol; (1:N)'], [Jcol; lamF_idx(:)], [Veq; ones(N,1)], N, nVar);
    meta.eq_lamF_end = 3*N;
    timing_eq.lamF = toc(t_lam_f1_equality);

    % (iv) selected_latency equality: ℓ_sel(n) - Σβ·lat(m,host) = 0
    %      Unlike (ii)/(iii), the coefficient depends on both m AND host, so
    %      it needs a genuine (m,host) lookup -- same two-key pattern as
    %      §5.3's X/sec mapping: broadcast latency_values_scaled (m,host)
    %      across the covered-node dimension, then apply the SAME
    %      permute/reshape used to build betaByN/Jcol above, so row r of
    %      column n here lines up with the identical (m,host) pair as
    %      Jcol's row r of column n.
    t_selected_lat_equality = tic;
    meta.eq_lat_start = 3*N+1;
    latArr = repmat(reshape(-latency_values_scaled, [M,1,N]), [1,N,1]);  % (m,n,host)
    Veq = reshape(permute(latArr, [1,3,2]), M*N, N);                     % (m,host) x covered
    Veq = Veq(:);
    Aeq(3*N+1:4*N, :) = sparse([Icol; (1:N)'], [Jcol; lat_idx(:)], [Veq; ones(N,1)], N, nVar);
    meta.eq_lat_end = 4*N;
    timing_eq.lat = toc(t_selected_lat_equality);

    build_time = toc(t_build);
    timing.build_total = build_time;

    %% 7) Solve
    %----------------------------------------------------------------------

    % HiGHS through highspy, in the order of highs_solve.py: mip_rel_gap, mip_abs_gap,
    % primal_feasibility_tolerance, mip_feasibility_tolerance, time_limit (s), mip_max_nodes.
    % Stopping rule as intlinprog's in R2025b (relative gap 1e-4 as solve_milp.m sets it, absolute
    % gap 1e-6, 7200 s, 1e7 nodes); feasibility tolerances at HiGHS's defaults (1e-7 and 1e-6).
    highs_options = [1e-4, 1e-6, 1e-7, 1e-6, 7200, 1e7];

    t0 = tic;
    [v,fval,exitflag,output] = highs_bridge(f, intcon, A, b, Aeq, beq, lb, ub, highs_options, solver_python);
    solve_time = toc(t0);
    timing.solve = solve_time;

    % output.relativegap is [] (not NaN) when intlinprog finds no feasible
    % point at all -- normalize so callers always get a scalar.
    if isempty(output.relativegap)
        relativegap = NaN;
    else
        relativegap = output.relativegap;
    end

    % Fallback if no solution
    if exitflag <= 0 || isempty(v)
        warning("No MILP solution (exitflag=%d). Returning empty sol.", exitflag);
        sol = struct();
        sol.exitflag   = exitflag;
        sol.solve_time = solve_time;
        sol.relativegap = relativegap;
        sol.solver          = "highspy";
        sol.solver_version  = string(output.solver_version);
        sol.solver_run_time = output.run_time;
        sol.mip_nodes       = output.numnodes;
        sol.X_bin           = zeros(M, N);
        sol.z_bin           = zeros(N, 1);
        sol.y_bin           = zeros(R, 1);
        sol.alpha           = zeros(M, N, N);
        sol.beta            = zeros(M, N, N);
        sol.lambda_accuracy = zeros(N,1);
        sol.lambda_f1       = zeros(N,1);
        sol.selected_latency= zeros(N,1);
        sol.fval            = NaN;
        sol.slacks          = [];
        sol.binding_rows    = [];
        sol.eq_slacks       = [];
        sol.eq_binding_rows = [];
        sol.binding         = struct();
        sol.binding_eq      = struct();
        sol.row_meta        = struct();
        sol.timing          = timing;
        sol.timing_eq       = timing_eq;
        sol.meta.lat_scale  = LAT_SCALE;
        sol.dims            = struct('M',M,'N',N,'R',R,'J',J,'D',D,'nVar',nVar, ...
                                'nRowsA',size(A,1),'nRowsAeq',size(Aeq,1));
        return;
    end

    %% 8) Slack & binding diagnostics
    %----------------------------------------------------------------------
    tol = 1e-6;
    slacks       = b - A*v;                  % inequalities
    binding_rows = find(abs(slacks)<=tol);

    eq_slacks       = beq - Aeq*v;           % equalities
    eq_binding_rows = find(abs(eq_slacks)<=tol);

    sol.slacks          = slacks;
    sol.binding_rows    = binding_rows;
    sol.eq_slacks       = eq_slacks;
    sol.eq_binding_rows = eq_binding_rows;

    % Grouped binding indices by block
    sol.binding = struct();
    sol.binding_eq = struct();
    sol.row_meta = meta;
    sol.timing = timing;
    sol.timing_eq = timing_eq;

    sol.binding.gate     = intersect(binding_rows, meta.gate_start:meta.gate_end);
    sol.binding.noghost  = intersect(binding_rows, meta.noghost_start:meta.noghost_end);
    sol.binding.model_cap= intersect(binding_rows, meta.model_cap_start:meta.model_cap_end);
    sol.binding.cover    = intersect(binding_rows, meta.cover_start:meta.cover_end);
    sol.binding.reqcov   = intersect(binding_rows, meta.reqcov_start:meta.reqcov_end);
    sol.binding.beta     = intersect(binding_rows, meta.beta_start:meta.beta_end);
    sol.binding.xuse     = intersect(binding_rows, meta.xuse_start:meta.xuse_end);
    sol.binding.sec      = intersect(binding_rows, meta.sec_start:meta.sec_end);
    sol.binding.latr     = intersect(binding_rows, meta.latreq_start:meta.latreq_end);
    sol.binding.cpu      = intersect(binding_rows, meta.cpu_start:meta.cpu_end);
    sol.binding.bw       = intersect(binding_rows, meta.bw_start:meta.bw_end);

    sol.binding_eq.beta_sum = (meta.eq_beta_sum_start:meta.eq_beta_sum_end)';
    sol.binding_eq.lamA     = (meta.eq_lamA_start:meta.eq_lamA_end)';
    sol.binding_eq.lamF     = (meta.eq_lamF_start:meta.eq_lamF_end)';
    sol.binding_eq.lat      = (meta.eq_lat_start:meta.eq_lat_end)';

    %% 9) Unpack solution vector
    %----------------------------------------------------------------------
    sol.X_bin           = reshape(round(v(X_idx)),   M, N);
    sol.z_bin           = round(v(z_idx));               % << NEW
    sol.y_bin           = round(v(y_idx));

    tmpA                = reshape(round(v(alpha_idx)), [M, N, N]);
    sol.alpha           = permute(tmpA, [1,3,2]);    % (M, host, covered)

    tmpB                = reshape(round(v(beta_idx)),  [M, N, N]);
    sol.beta            = permute(tmpB, [1,3,2]);     % (M, host, covered)

    sol.lambda_accuracy = v(lamA_idx);
    sol.lambda_f1       = v(lamF_idx);
    % sol.selected_latency= v(lat_idx);
    sol.selected_latency = v(lat_idx) * LAT_SCALE;   % back to ms for everyone else
    sol.meta.lat_scale   = LAT_SCALE;                % optional breadcrumb

    sol.fval            = -fval;

    sol.exitflag    = exitflag;
    sol.solve_time  = solve_time;
    sol.relativegap = relativegap;
    sol.solver          = "highspy";
    sol.solver_version  = string(output.solver_version);
    sol.solver_run_time = output.run_time;
    sol.mip_nodes       = output.numnodes;
    sol.dims        = struct('M',M,'N',N,'R',R,'J',J,'D',D,'nVar',nVar, ...
                             'nRowsA',size(A,1),'nRowsAeq',size(Aeq,1));
end


function [x, fval, exitflag, output] = highs_bridge(f, intcon, A, b, Aeq, beq, lb, ub, highs_options, solver_python)
%HIGHS_BRIDGE  Solve intlinprog's problem (minimize f'x) with highs_solve.py.
%   Returns what section 7 reads from intlinprog: x and fval ([] without a feasible point), the
%   exit flag (intlinprog's codes) and output.relativegap ([] without a feasible point), plus
%   output.solver_version, output.run_time and output.numnodes. The model goes to the script in a
%   binary file whose layout is given in highs_solve.py; both files are temporary.
    format_version = 1;     % FORMAT_VERSION of highs_solve.py
    script = fullfile(fileparts(mfilename('fullpath')), 'highs_solve.py');
    n = numel(f);
    assert(numel(lb) == n && numel(ub) == n && numel(b) == size(A,1) && numel(beq) == size(Aeq,1) && ...
           (isempty(A) || size(A,2) == n) && (isempty(Aeq) || size(Aeq,2) == n), ...
           'solve_milp_highspy:size', 'Inconsistent model sizes.');

    [Ii, Ij, Iv] = find(A);
    [Ei, Ej, Ev] = find(Aeq);
    fin  = [tempname '_highs_in.bin'];
    fout = [tempname '_highs_out.bin'];
    cleanup = onCleanup(@() delete_files({fin, fout}));

    fid = fopen(fin, 'w', 'ieee-le');
    assert(fid > 0, 'solve_milp_highspy:file', 'Cannot write %s.', fin);
    fwrite(fid, int64([n, size(A,1), size(Aeq,1), numel(Iv), numel(Ev), numel(intcon), format_version, 0]), 'int64');
    fwrite(fid, highs_options, 'double');
    fwrite(fid, [f(:); lb(:); ub(:)], 'double');
    fwrite(fid, int64([Ii(:); Ij(:)] - 1), 'int64');     % rows, then columns (0-based)
    fwrite(fid, [Iv(:); b(:)], 'double');
    fwrite(fid, int64([Ei(:); Ej(:)] - 1), 'int64');
    fwrite(fid, [Ev(:); beq(:)], 'double');
    fwrite(fid, int64(intcon(:) - 1), 'int64');
    fclose(fid);

    [status, msg] = system(sprintf('"%s" "%s" "%s" "%s" 2>&1', solver_python, script, fin, fout));
    if status ~= 0
        error('solve_milp_highspy:python', 'highs_solve.py failed (exit status %d):\n%s', status, strtrim(msg));
    end

    fid = fopen(fout, 'r', 'ieee-le');
    assert(fid > 0, 'solve_milp_highspy:file', 'highs_solve.py wrote no output file.');
    iv = fread(fid, 8, 'int64=>double');
    dv = fread(fid, 4, 'double');
    x  = fread(fid, n, 'double');
    extra = fread(fid, 1, 'uint8');
    fclose(fid);
    if numel(iv) ~= 8 || numel(dv) ~= 4 || numel(x) ~= n || ~isempty(extra) || iv(1) ~= format_version
        error('solve_milp_highspy:file', 'Unexpected output file from highs_solve.py.');
    end

    exitflag = iv(2);
    output = struct('relativegap', dv(2), 'solver_version', sprintf('%d.%d.%d', iv(5), iv(6), iv(7)), ...
                    'run_time', dv(4), 'numnodes', iv(4));
    if iv(3) == 1
        fval = dv(1);
        % The objective HiGHS reports must equal f'x: a check on the transfer in both directions.
        if abs(f(:)'*x - fval) > 1e-6*max(1, abs(fval))
            error('solve_milp_highspy:transfer', 'HiGHS objective %.10g differs from f''x = %.10g.', fval, f(:)'*x);
        end
    else
        x = []; fval = []; output.relativegap = [];
    end
end


function delete_files(paths)
    for k = 1:numel(paths)
        if isfile(paths{k})
            delete(paths{k});
        end
    end
end
