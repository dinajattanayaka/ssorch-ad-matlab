function [feas, violations] = check_feasibility( ...
    topo, org, requests, sol, ...
    data_rate_values, omega, kpi_need, ...
    accuracy_sign, f1_score_sign, ...   
    accuracy_values, f1_score_values, ...
    latency_values, cpu_consump_values, ...
    sec_coverage_avail, active_nodes, ...
    max_models_per_node, ...             
    omega_avail, kpi_ifc_mask)
%CHECK_FEASIBILITY  Verify a solution against the (z-gated) single-selector MILP
%
%  [feas, violations] = CHECK_FEASIBILITY( ...
%      topo, org, requests, sol, ...
%      data_rate_values, omega, kpi_need, ...
%      accuracy_sign, f1_score_sign, ...
%      accuracy_values, f1_score_values, ...
%      latency_values, cpu_consump_values, ...
%      sec_coverage_avail, active_nodes, ...
%      max_models_per_node, ...      % NEW
%      omega_avail, kpi_ifc_mask)
%
%  Semantics checked (aligned with solve_milp):
%    - z(n) ∈ {0,1}, with bound 0 ≤ z(n) ≤ 1 − active_nodes(n)  (no re-activating active nodes)
%    - Placement gating:           X(m,n) ≤ active_nodes(n) + z(n)
%    - No “ghost” activations:     z(n) ≤ Σ_m X(m,n)
%    - Per-node model cap:         Σ_m X(m,n) ≤ max_models_per_node(n)·(active_nodes(n) + z(n))
%    - α linkage:  α ≥ X·sec, α ≤ X, α ≤ sec
%    - Coverage:   ∑_{m,host} α(m,host→n) ≥ 1  (per covered node)
%    - β linkage & selector: β ≤ α and ∑_{m,host} β(m,host→n) = 1  (single-selector)
%    - Deployment-usage linkage: X(m,host) ≤ ∑_covered β(m,host,covered)  (Eq.11 —
%      a model deployed but never selected as any node's provider is unnecessary)
%    - Selector equalities: λ^A/F(n) and ℓ_sel(n) equal the β-weighted sums
%    - Request thresholds (per request/per node): global signs, convex mixing of org vs req
%    - CPU capacity: Σ_m Σ_covered cpu(m)β(m,n,covered) + init_cpu(n)(1−a(n))z(n) ≤ cpu_threshold(n)
%    - Bandwidth constraints: β-scaled accounting (charges only the actually
%      assigned provider, not merely-eligible-but-unassigned hosts) with
%      kpi_need, ω, σ, ω_avail, kpi_ifc_mask
%    - Variable domains: binaries and continuous upper bounds
%
%  Inputs (key shapes):
%    topo.N                           scalar
%    topo.sigma        (N×N×J×D×N)    link incidence (src nd → dst ndd, interface j, source d → host h)
%    topo.bw_threshold (N×N×J)
%    topo.cpu_threshold(N×1)
%    topo.init_cpu_values(N×1)
%    org.latency_threshold (N×1)
%    org.accuracy_threshold(N×1)
%    org.f1_threshold     (N×1)
%    requests.value        (R×1)
%    requests.lat_threshold(R×N)
%    requests.acc_threshold(R×N)
%    requests.f1_threshold (R×N)
%    sol.X_bin          (M×N)
%    sol.y_bin          (R×1)
%    sol.alpha          (M×N×N)   % orientation: (m,host,covered)
%    sol.beta           (M×N×N)   % orientation: (m,host,covered)
%    sol.lambda_accuracy (N×1)
%    sol.lambda_f1       (N×1)
%    sol.selected_latency(N×1)    
%    data_rate_values (M×K)
%    omega            (K×D)
%    kpi_need         (M×K) logical
%    accuracy_sign    scalar ±1
%    f1_score_sign    scalar ±1
%    accuracy_values  (M×1)
%    f1_score_values  (M×1)
%    latency_values   (M×N)        % latency if model m hosted at node host
%    cpu_consump_values (M×1)
%    sec_coverage_avail     (M×N×N)      % 1 if model m at host covers node covered and all the kpm are available
%    active_nodes     (N×1) binary
%    omega_avail      (D×N) logical; 1 if source d can send KPIs to host n
%    kpi_ifc_mask      K×J logical; which KPIs ride each interface j
%    sol.z_bin         (N×1)   % model limit for each node
%
%  Outputs:
%    feas        true if no violations found
%    violations  cell array of diagnostic strings
%  Notes:
%    - Feasibility only (not objective value).
%    - All loops mirror solver indexing: alpha/beta are (m,host,covered).
% ------------------------------------------------------------------------------

    tol = 1e-4;

    violations = {};

    %% Unpack solution / shapes
    X        = sol.X_bin;              % M×N
    y        = sol.y_bin;              % R×1
    alpha    = sol.alpha;              % M×N×N  (m,host,covered)
    beta     = sol.beta;               % M×N×N  (m,host,covered)
    lamAcc   = sol.lambda_accuracy;    % N×1
    lamF1    = sol.lambda_f1;          % N×1
    selLat   = sol.selected_latency;   % N×1
    z        = sol.z_bin;              % N×1  <-- NEW

    [M,N] = size(X);
    R     = numel(y);
    J     = size(topo.bw_threshold,3);
    D     = size(omega,2);

    sa = accuracy_sign;
    sf = f1_score_sign;

    % Threshold matrices
    acc_req = requests.acc_threshold;   % R×N
    f1_req  = requests.f1_threshold;    % R×N
    lat_req = requests.lat_threshold;   % R×N

    orgLat = org.latency_threshold;     % N×1
    orgAcc = org.accuracy_threshold;    % N×1
    orgF1  = org.f1_threshold;          % N×1

    % Topology / capacities
    cpuCap  = topo.cpu_threshold;       % N×1
    initCpu = topo.init_cpu_values;     % N×1
    sigma   = topo.sigma;               % N×N×J×D×N
    bwCap   = topo.bw_threshold;        % N×N×J

    % Shapes sanity
    sc_sz = size(sec_coverage_avail);
    assert(numel(sc_sz)>=3 && sc_sz(1)==M && sc_sz(2)==N && sc_sz(3)==N, ...
        'sec_coverage_avail must be M×N×N; got [%s]', num2str(sc_sz));
    lv_sz = size(latency_values);
    assert(isequal(lv_sz, [M N]), 'latency_values must be M×N; got [%s]', num2str(lv_sz));
    if isscalar(max_models_per_node), max_models_per_node = repmat(max_models_per_node, N, 1); end
    assert(isequal(size(max_models_per_node), [N 1]), 'max_models_per_node must be N×1');


    % --- Compute model-implied domains (same domains the MILP used) ---
    min_accuracy = min(accuracy_values);
    max_accuracy = max(accuracy_values);

    min_f1_score = min(f1_score_values);
    max_f1_score = max(f1_score_values);

    min_latency  = min(latency_values(:));   % ms (unscaled here)
    max_latency  = max(latency_values(:));   % ms



    %% A) z(n) bounds: 0 ≤ z(n) ≤ 1 − a(n); and binary
    for n = 1:N
        if z(n) < -tol || z(n) > 1 - active_nodes(n) + tol
            violations{end+1} = sprintf('z(%d)=%.6f violates 0≤z≤1−a (a=%d)', n, z(n), active_nodes(n));
        end
        if ~ismember(z(n), [0 1])
            violations{end+1} = sprintf('z(%d)=%.6f is not binary', n, z(n));
        end
    end

    %% B) Placement gating: X(m,n) ≤ a(n) + z(n)
    for n = 1:N
        gate = active_nodes(n) + z(n);
        for m = 1:M
            if X(m,n) - tol > gate
                violations{end+1} = sprintf('Gate: X(%d,%d)=1 but a+z=%.6f', m, n, gate);
            end
        end
    end

    %% C) No-ghost activations: z(n) ≤ Σ_m X(m,n)
    for n = 1:N
        if z(n) - tol > sum(X(:,n))
            violations{end+1} = sprintf('No-ghost: z(%d)=1 but Σ_m X(:,%d)=%.6f', n, n, sum(X(:,n)));
        end
    end

    %% D) Per-node model cap: Σ_m X(m,n) ≤ cap(n)·(a(n)+z(n))
    for n = 1:N
        lhs = sum(X(:,n));
        rhs = max_models_per_node(n) * (active_nodes(n) + z(n));
        if lhs - tol > rhs
            violations{end+1} = sprintf('Model-cap node %d: sumX=%.6f > cap*(a+z)=%.6f', n, lhs, rhs);
        end
    end

    %% 1) α linkage: α ≥ X·sec, α ≤ X, α ≤ sec
    for m = 1:M
        for host = 1:N
            for covered = 1:N
                S = sec_coverage_avail(m,host,covered);
                aval = alpha(m,host,covered);
                x = X(m,host);

                if aval + tol < x*S
                    violations{end+1} = sprintf('α(%d,%d→%d)=%.6f < X·cov=%.6f', ...
                                                 m, host, covered, aval, x*S);
                end
                if aval - tol > x
                    violations{end+1} = sprintf('α(%d,%d→%d)=%.6f > X(%d,%d)=%.0f', ...
                                                 m, host, covered, aval, m, host, x);
                end
                if aval - tol > S
                    violations{end+1} = sprintf('α(%d,%d→%d)=%.6f > cov=%.6f', ...
                                                 m, host, covered, aval, S);
                end
            end
        end
    end

    %% 2) Coverage requirement: Σ_{m,host} α(m,host→covered) ≥ 1
    for covered = 1:N
        covsum = sum(alpha(:,:,covered), 'all');
        if covsum + tol < 1
            violations{end+1} = sprintf('Node %d uncovered: sum α=%.6f < 1', covered, covsum);
        end
    end

    %% 3) β linkage & selector: β ≤ α and Σ β = 1
    for m = 1:M
        for host = 1:N
            for covered = 1:N
                if beta(m,host,covered) - tol > alpha(m,host,covered)
                    violations{end+1} = sprintf('β(%d,%d→%d)=%.6f > α', ...
                                                 m, host, covered, beta(m,host,covered));
                end
            end
        end
    end
    for covered = 1:N
        sumb = sum(beta(:,:,covered), 'all');
        if abs(sumb - 1) > tol
            violations{end+1} = sprintf('Node %d: sum β=%.6f ≠ 1', covered, sumb);
        end
    end

    %% 4) Deployment-usage linkage: X(m,host) ≤ Σ_covered β(m,host,covered)  (Eq.11)
    for m = 1:M
        for host = 1:N
            sumBeta = sum(beta(m,host,:));
            if X(m,host) - tol > sumBeta
                violations{end+1} = sprintf('X(%d,%d)=1 but never selected by any covered node: Σβ=%.6f', ...
                                             m, host, sumBeta);
            end
        end
    end

    %% 5) Selector equalities (KPIs and latency)
    for covered = 1:N
        sumAcc = 0; sumF1 = 0; sumLat = 0;
        for host = 1:N
            for m = 1:M
                b = beta(m,host,covered);
                sumAcc = sumAcc + b * accuracy_values(m);
                sumF1  = sumF1  + b * f1_score_values(m);
                sumLat = sumLat + b * latency_values(m,host);
            end
        end
        if abs(lamAcc(covered) - sumAcc) > tol
            violations{end+1} = sprintf('λ_acc(%d)=%.8f ≠ Σβ·acc=%.8f', covered, lamAcc(covered), sumAcc);
        end
        if abs(lamF1(covered) - sumF1) > tol
            violations{end+1} = sprintf('λ_f1(%d)=%.8f ≠ Σβ·f1=%.8f', covered, lamF1(covered), sumF1);
        end
        if abs(selLat(covered) - sumLat) > tol
            violations{end+1} = sprintf('ℓ_sel(%d)=%.8f ≠ Σβ·lat=%.8f', covered, selLat(covered), sumLat);
        end
    end

    %% 6) Performance thresholds per request/node
    for r = 1:R
        for n = 1:N
            rhsA = y(r)*acc_req(r,n) + (1-y(r))*orgAcc(n);
            rhsF = y(r)*f1_req(r,n)  + (1-y(r))*orgF1(n);

            if sa==+1
                if lamAcc(n) + tol < rhsA
                    violations{end+1} = sprintf('Req %d, ACC node %d: λ_acc=%.6f < thr=%.6f', ...
                                                 r, n, lamAcc(n), rhsA);
                end
            else
                if lamAcc(n) - tol > rhsA
                    violations{end+1} = sprintf('Req %d, ACC node %d: λ_acc=%.6f > thr=%.6f', ...
                                                 r, n, lamAcc(n), rhsA);
                end
            end

            if sf==+1
                if lamF1(n) + tol < rhsF
                    violations{end+1} = sprintf('Req %d, F1 node %d: λ_f1=%.6f < thr=%.6f', ...
                                                 r, n, lamF1(n), rhsF);
                end
            else
                if lamF1(n) - tol > rhsF
                    violations{end+1} = sprintf('Req %d, F1 node %d: λ_f1=%.6f > thr=%.6f', ...
                                                 r, n, lamF1(n), rhsF);
                end
            end
        end
    end

    %% 7) Latency thresholds per request/node
    for r = 1:R
        for n = 1:N
            thr = y(r)*lat_req(r,n) + (1-y(r))*orgLat(n);
            if selLat(n) - tol > thr
                violations{end+1} = sprintf('Req %d, node %d: ℓ_sel=%.6f > thr=%.6f', r, n, selLat(n), thr);
            end
        end
    end

    %% 8) CPU capacity per host (node) — Eq.17, β-scaled: cost tracks assigned coverage
    for n = 1:N
        base = sum(sum(beta(:,n,:) .* cpu_consump_values, 1), 3);  % Σ_m Σ_covered cpu(m)*β(m,n,covered)
        init = initCpu(n) * (1 - active_nodes(n)) * z(n);  % charged once if we activate
        if base + init - tol > cpuCap(n)
            violations{end+1} = sprintf('CPU node %d: usage=%.6f > cap=%.6f', ...
                                         n, base+init, cpuCap(n));
        end
    end

    %% 9) Bandwidth constraints (Eq.18′, β-scaled; mirrors solver)
    MK = (data_rate_values .* double(kpi_need));   % M×K
    betaP = permute(beta, [1,3,2]);                % (m,covered=d,host) — matches T's (M,D,N) axes below
    for nd = 1:N
        for ndd = 1:N
            for j = 1:J
                if ~any(sigma(nd,ndd,j,:,:), 'all'), continue; end

                mask_j = double(kpi_ifc_mask(:, j)).';   % 1×K
                if ~any(mask_j), continue; end
                MK_j = MK .* mask_j;                     % M×K

                B_j = MK_j * omega;                      % (M×D)

                sig = reshape(sigma(nd,ndd,j,:,:), [D, N]);   % D×N
                sig_eff = logical(sig) & logical(omega_avail);
                if ~any(sig_eff, 'all'), continue; end

                % T(m,d,host) = B_j(m,d) * sig_eff(d,host); charge only the
                % actually-assigned provider (β), not every eligible-but-
                % unassigned host (X).
                T = B_j .* reshape(sig_eff, [1, D, N]);
                total_bw = sum(T(:) .* betaP(:));

                if total_bw - tol > bwCap(nd,ndd,j)
                    violations{end+1} = sprintf('BW %d→%d (j=%d): usage=%.6f > cap=%.6f', ...
                        nd, ndd, j, total_bw, bwCap(nd,ndd,j));
                end
            end
        end
    end

    %% 10) Domain checks (match MILP variable bounds)
    if any(~ismember(X(:), [0 1])),      violations{end+1} = 'X contains non-binary entries'; end
    if any(~ismember(y(:), [0 1])),      violations{end+1} = 'y contains non-binary entries'; end
    if any(~ismember(alpha(:), [0 1])),  violations{end+1} = 'alpha contains non-binary entries'; end
    if any(~ismember(beta(:),  [0 1])),  violations{end+1} = 'beta contains non-binary entries'; end
    if any(~ismember(z(:), [0 1])),      violations{end+1} = 'z contains non-binary entries'; end

    % λ_A, λ_F, and ℓ_sel must lie within model-implied ranges
    if any(lamAcc < min_accuracy - tol) || any(lamAcc > max_accuracy + tol)
        violations{end+1} = sprintf('lambda_accuracy out of bounds [%.6f, %.6f]', min_accuracy, max_accuracy);
    end
    if any(lamF1  < min_f1_score - tol) || any(lamF1  > max_f1_score + tol)
        violations{end+1} = sprintf('lambda_f1 out of bounds [%.6f, %.6f]', min_f1_score, max_f1_score);
    end
    if any(selLat < min_latency - tol) || any(selLat > max_latency + tol)
        violations{end+1} = sprintf('selected_latency out of bounds [%.6f, %.6f]', min_latency, max_latency);
    end


    %% Result
    feas = isempty(violations);
    if ~feas
        fprintf('Feasibility FAILED: %d violations\n', numel(violations));
        for i = 1:numel(violations), fprintf('  - %s\n', violations{i}); end
    end
end
