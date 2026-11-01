function sol = baseline_score_plan(prov_model, prov_host, ...
        topo, org, requests, ...
        data_rate_values, omega, kpi_need, ...
        accuracy_sign, f1_score_sign, ...
        accuracy_perf_weight, f1_perf_weight, ...
        accuracy_values, f1_score_values, ...
        latency_values, cpu_consump_values, ...
        sec_coverage_avail, active_nodes, ~, objective_weights, ...
        omega_avail, kpi_ifc_mask, opts)
%BASELINE_SCORE_PLAN  Score a complete placement plan directly, without a solver.
%
%   sol = baseline_score_plan(prov_model, prov_host, <inputs of solve_milp>, opts)
%
%   A plan names, for every node n, the model prov_model(n) that covers it and
%   the host prov_host(n) that runs that model (the node itself or one of its
%   ancestors). With one model per host the whole placement follows from it:
%   X(m,host) is 1 exactly for the (model, host) pairs that appear in the plan,
%   beta(m,host,n) is 1 exactly for the pair covering node n, and
%   alpha = X * eligibility (the linkage rows of solve_milp force that).
%
%   Everything else solve_milp would decide is a function of the plan:
%     - lambda_accuracy(n), lambda_f1(n), selected_latency(n) are the accuracy,
%       F1 and latency of the covering model (latency also depends on the host);
%     - y(r) = 1 exactly when every node meets request r's accuracy, F1 and
%       latency thresholds (the request rows of solve_milp give a node the
%       request's thresholds when y(r) = 1 and the fallback thresholds when
%       y(r) = 0, and rewarding y never costs anything);
%     - z(host) = 1 for a used host that is not active at baseline.
%   fval is the objective exactly as the driver recomputes it from a solution:
%       w_req * sum(y .* value) + w_perf * (accuracy and F1 terms) - w_cpu * CPU.
%
%   This function does NOT check capacities, the one-model-per-host rule or the
%   fallback thresholds; check_feasibility does that independently on the sol
%   returned here. It does check that every (model, host, node) triple of the
%   plan is eligible, because the tensors below are meaningless otherwise.
%
% Inputs
%   prov_model, prov_host   N x 1 integer vectors (model index in 1..M, host index in 1..N)
%   <inputs of solve_milp>  same names, order and meaning as in solve_milp.m;
%                           max_models_per_node is accepted but not used here
%   opts (optional struct)
%     light      (default false) return only the fields needed to compare plans
%                quickly (fval, y_bin, lambda_accuracy, lambda_f1,
%                selected_latency, cpu_used_host, fallback_ok); no M x N x N tensors
%     bandwidth  (default false) also return bw_used (N x N x J), the load on
%                every link, computed like the bandwidth rows of solve_milp
%
% Output sol
%   full: X_bin (M x N), z_bin (N x 1), y_bin (R x 1), alpha, beta (M x N x N,
%         orientation (model, host, covered)), lambda_accuracy, lambda_f1,
%         selected_latency (N x 1), fval, exitflag (1), solve_time (0, to be
%         set by the caller), relativegap (NaN), dims (struct, solver sizes
%         NaN), cpu_used_host (N x 1), fallback_ok (logical), [bw_used]
%   light: see opts.light
%
    if nargin < 23 || isempty(opts), opts = struct(); end
    light   = isfield(opts, 'light')     && logical(opts.light);
    want_bw = isfield(opts, 'bandwidth') && logical(opts.bandwidth);

    tol = 1e-9;     % threshold comparisons (same value in baseline_heuristic.m)

    N = topo.N;
    M = numel(accuracy_values);
    R = numel(requests.value);

    % ---------- the plan ----------
    pm = double(prov_model(:));
    ph = double(prov_host(:));
    if numel(pm) ~= N || numel(ph) ~= N
        error('baseline_score_plan:badPlan', ...
              'The plan must give one model and one host for each of the %d nodes (got %d and %d).', ...
              N, numel(pm), numel(ph));
    end
    if any(pm < 1 | pm > M | pm ~= round(pm)) || any(ph < 1 | ph > N | ph ~= round(ph))
        error('baseline_score_plan:badPlan', ...
              'Model indices must be integers in 1..%d and host indices integers in 1..%d.', M, N);
    end
    lin_beta = sub2ind([M N N], pm, ph, (1:N).');
    elig = sec_coverage_avail(lin_beta) > 0.5;
    if ~all(elig)
        bad = find(~elig, 1);
        error('baseline_score_plan:notEligible', ...
              'Node %d cannot be covered by model %d on host %d (eligibility is 0).', bad, pm(bad), ph(bad));
    end

    % ---------- what the covering models give each node ----------
    lam_acc  = accuracy_values(pm);
    lam_acc  = lam_acc(:);
    lam_f1   = f1_score_values(pm);
    lam_f1   = lam_f1(:);
    sel_lat  = latency_values(sub2ind([M N], pm, ph));
    sel_lat  = sel_lat(:);
    cpu_node = cpu_consump_values(pm);
    cpu_node = cpu_node(:);

    % ---------- requests: y(r) = 1 iff every node meets request r's thresholds ----------
    sa = accuracy_sign;
    sf = f1_score_sign;
    ok_req = all(sa * (lam_acc.' - requests.acc_threshold) >= -tol, 2) ...
           & all(sf * (lam_f1.'  - requests.f1_threshold)  >= -tol, 2) ...
           & all((sel_lat.' - requests.lat_threshold) <= tol, 2);
    y = double(ok_req);

    % Fallback thresholds hold at every node? (needed for the y = 0 requests)
    fallback_ok = all(sa * (lam_acc - org.accuracy_threshold(:)) >= -tol) ...
               && all(sf * (lam_f1  - org.f1_threshold(:))      >= -tol) ...
               && all((sel_lat - org.latency_threshold(:))      <= tol);

    % ---------- placement, activation, CPU ----------
    X = zeros(M, N);
    X(sub2ind([M N], pm, ph)) = 1;
    a = double(active_nodes(:));
    z = double(any(X, 1).' & a < 0.5);
    init_cost = topo.init_cpu_values(:) .* (1 - a) .* z;
    cpu_host  = accumarray(ph, cpu_node, [N 1]) + init_cost;

    % ---------- objective (as recomputed by the driver) ----------
    w = objective_weights(:);
    term_req  = y.' * requests.value(:);
    term_perf = accuracy_perf_weight * accuracy_sign * sum(lam_acc) ...
              + f1_perf_weight       * f1_score_sign * sum(lam_f1);
    term_cpu  = sum(cpu_node) + sum(init_cost);
    fval = w(1) * term_req + w(2) * term_perf - w(3) * term_cpu;

    sol = struct();
    sol.fval             = fval;
    sol.y_bin            = y;
    sol.lambda_accuracy  = lam_acc;
    sol.lambda_f1        = lam_f1;
    sol.selected_latency = sel_lat;
    sol.cpu_used_host    = cpu_host;
    sol.fallback_ok      = fallback_ok;

    % ---------- bandwidth load per link (optional) ----------
    if want_bw
        J = size(topo.bw_threshold, 3);
        if size(omega, 2) ~= N
            error('baseline_score_plan:badSources', ...
                  'Bandwidth scoring assumes every source is a node (D == N); got D = %d, N = %d.', size(omega, 2), N);
        end
        MK = data_rate_values .* double(kpi_need);              % M x K
        bw_used = zeros(N, N, J);
        for j = 1:J
            mask_j = double(kpi_ifc_mask(:, j)).';               % 1 x K: KPIs that ride interface j
            if ~any(mask_j), continue; end
            B_j = (MK .* mask_j) * omega;                        % M x D: rate of model m for source d on interface j
            for n = 1:N
                rate = B_j(pm(n), n);
                if rate == 0 || ~omega_avail(n, ph(n)), continue; end
                bw_used(:, :, j) = bw_used(:, :, j) + rate * double(topo.sigma(:, :, j, n, ph(n)));
            end
        end
        sol.bw_used = bw_used;
    end

    if light
        return
    end

    % ---------- full solution tensors, laid out like solve_milp's sol ----------
    beta = zeros(M, N, N);
    beta(lin_beta) = 1;
    alpha = X .* double(sec_coverage_avail > 0.5);               % (model, host, covered)

    sol.X_bin        = X;
    sol.z_bin        = z;
    sol.alpha        = alpha;
    sol.beta         = beta;
    sol.exitflag     = 1;
    sol.solve_time   = 0;
    sol.relativegap  = NaN;
    sol.dims         = struct('M', M, 'N', N, 'R', R, 'J', size(topo.bw_threshold, 3), 'D', size(omega, 2), ...
                              'nVar', NaN, 'nRowsA', NaN, 'nRowsAeq', NaN);
end
