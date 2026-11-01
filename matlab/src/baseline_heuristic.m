function sol = baseline_heuristic(method, rng_seed, ...
        topo, org, requests, ...
        data_rate_values, omega, kpi_need, ...
        accuracy_sign, f1_score_sign, ...
        accuracy_perf_weight, f1_perf_weight, ...
        accuracy_values, f1_score_values, ...
        latency_values, cpu_consump_values, ...
        sec_coverage_avail, active_nodes, max_models_per_node, objective_weights, ...
        omega_avail, kpi_ifc_mask)
%BASELINE_HEURISTIC  Solver-free placement methods (greedy, random) for the baseline comparison.
%
%   sol = baseline_heuristic(method, rng_seed, <inputs of solve_milp>)
%
%   Takes the inputs of solve_milp.m (after the method name and an RNG seed) and
%   returns a sol with the layout solve_milp returns, so the driver can call it
%   at the solve_milp call site. No optimization solver is involved. A method
%   builds a plan (one covering model and one host for every node) with
%   ordinary logic, and baseline_score_plan.m turns the plan into the full sol.
%   check_feasibility then verifies that sol independently, as for any method.
%
%   method
%     'greedy'           1) Every node takes its best admissible option while
%                           ignoring requests. "Best" is the node's own
%                           contribution to the objective: accuracy and F1 reward
%                           minus CPU cost, at the run's objective weights.
%                        2) Then, repeatedly: for every unserved request, build
%                           the cheapest set of provider changes that serves it
%                           (each failing node gets the best-scoring admissible
%                           option that meets the request), compute the exact
%                           change of the objective, and apply the change with
%                           the largest positive gain. Stop when none is positive.
%     'greedy_priority'  The same first step and the same changes, but requests
%                        are taken once, from the highest priority (value) down;
%                        a request's change is applied when its gain is positive.
%     'greedy_priority_exchange'
%                        'greedy_priority' with one more thing to try. A request's
%                        change cannot be built when the only option that meets it
%                        for a failing node is a model on a host that has no CPU or
%                        link capacity left. For each such option the users of that
%                        host are then tried one at a time: the user leaves for its
%                        own next-best admissible option that fits, the failing node
%                        takes the freed place, and the exchange with the best
%                        objective is kept (the other nodes the exchange moves must
%                        still meet the request). The change is judged by the same
%                        exact gain as any other. Where no capacity blocks an option,
%                        the plan is the one 'greedy_priority' gives.
%     'random'           Nodes are visited in random order; each draws uniformly
%                        among its admissible options. One draw per call.
%     'rule_light', 'rule_heavy'
%                        Test only: every node hosts its own tier's native
%                        lightweight (M7, M5, M3, M1) or heavyweight (M8, M6, M4,
%                        M2) model on itself. Used to check baseline_score_plan
%                        against the MILP-scored fixed rules.
%
%   Nothing decided earlier is revised. In the greedy methods a node whose
%   provider was changed by an applied change is frozen, and a host that serves
%   a frozen node keeps its model. In 'greedy_priority_exchange' a node that an
%   exchange displaces is frozen like any other changed node, and only nodes that
%   no applied change has touched can be displaced. 'random' builds the plan in
%   one pass.
%
%   Admissible option for node n: a pair (model m, host h) such that
%     - m on h is eligible to cover n (sec_coverage_avail) and meets n's
%       fallback thresholds (accuracy, F1, latency);
%     - (m, h) could also cover h itself within h's own fallback thresholds.
%       With one model per host this removes only options that can never occur
%       in a feasible plan (a DU or CU model on a Near-RT RIC: the RIC node can
%       only be covered by its own tier's models, and the host runs a single
%       model) or that are dominated by hosting the same model on the node itself
%       (a DU model on a CU: same accuracy, F1 and CPU cost, lower latency, no
%       bandwidth). Self-hosting is never removed;
%     - the host keeps a single model, stays within its CPU capacity, and no
%       link exceeds its bandwidth capacity.
%   The dominance argument assumes every host is active (no activation cost);
%   this function checks that and the one-model-per-host setting and stops
%   with an error otherwise.
%
% Inputs
%   method     'greedy' | 'greedy_priority' | 'greedy_priority_exchange' | 'random' |
%              'rule_light' | 'rule_heavy'
%   rng_seed   integer; used only by 'random' (private random stream: the global
%              random number generator is neither read nor changed)
%   <inputs of solve_milp>   same names, order and meaning as in solve_milp.m
%
% Output sol
%   Everything baseline_score_plan returns in full mode, plus
%     solve_time  seconds spent in this call, scoring included
%     heur        struct of scalar diagnostics, one per column Heur<Field> in the results:
%       Phase1Objective  objective after the first (request-blind) step; NaN for random and the rules
%       Moves            number of changes applied after the first step
%       NodesChanged     nodes whose provider differs from the first step
%       Restarts         random only: draws abandoned because a node had no admissible option
%       Evals            1 (the first-step plan) plus the number of plans the second step scored
%                        after building a request's change; the evaluations that rank the nodes
%                        an exchange could displace are not counted
%

    t_start = tic;

    method = lower(char(string(method)));
    known = {'greedy', 'greedy_priority', 'greedy_priority_exchange', 'random', 'rule_light', 'rule_heavy'};   % keep in sync with the driver
    if ~any(strcmp(method, known))
        error('baseline_heuristic:unknownMethod', ...
              'Unknown heuristic "%s". Known: %s.', method, strjoin(known, ', '));
    end

    N = topo.N;
    M = numel(accuracy_values);
    if ~all(active_nodes(:) == 1)
        error('baseline_heuristic:inactiveHosts', ...
              'The heuristics assume every host is active (no activation cost); %d host(s) are not.', nnz(active_nodes(:) ~= 1));
    end
    if ~all(max_models_per_node(:) == 1)
        error('baseline_heuristic:modelCap', 'The heuristics assume one model per host (Q = 1).');
    end
    if size(omega, 2) ~= N
        error('baseline_heuristic:badSources', ...
              'The heuristics assume every source is a node (D == N); got D = %d, N = %d.', size(omega, 2), N);
    end

    % Light-mode scorer: objective and request status of a complete plan.
    score_fn = @(pm, ph) baseline_score_plan(pm, ph, ...
            topo, org, requests, ...
            data_rate_values, omega, kpi_need, ...
            accuracy_sign, f1_score_sign, ...
            accuracy_perf_weight, f1_perf_weight, ...
            accuracy_values, f1_score_values, ...
            latency_values, cpu_consump_values, ...
            sec_coverage_avail, active_nodes, max_models_per_node, objective_weights, ...
            omega_avail, kpi_ifc_mask, struct('light', true));

    heur = struct('Phase1Objective', NaN, 'Moves', 0, 'NodesChanged', 0, 'Restarts', 0, 'Evals', 0);
    st = [];            % search state (empty for the fixed rules)

    switch method
        case {'rule_light', 'rule_heavy'}
            if M ~= 8
                error('baseline_heuristic:catalog', 'The fixed rules assume the eight-model catalog (a lightweight/heavyweight pair per tier).');
            end
            if strcmp(method, 'rule_light')
                native = [7; 5; 3; 1];      % tier 1..4 (Non-RT, Near-RT, CU, DU) -> lightweight model
            else
                native = [8; 6; 4; 2];      % tier 1..4 -> heavyweight model
            end
            plan_model = native(topo.level(:));
            plan_host  = (1:N).';

        case {'greedy', 'greedy_priority', 'greedy_priority_exchange'}
            ctx = build_ctx(topo, org, requests, data_rate_values, omega, kpi_need, ...
                    accuracy_sign, f1_score_sign, accuracy_perf_weight, f1_perf_weight, ...
                    accuracy_values, f1_score_values, latency_values, cpu_consump_values, ...
                    sec_coverage_avail, objective_weights, omega_avail, kpi_ifc_mask, score_fn);
            ctx.exchange = strcmp(method, 'greedy_priority_exchange');
            st = phase1_nodewise(ctx);
            plan1_model = st.pm;
            plan1_host  = st.ph;
            f_phase1 = eval_state(ctx, st);
            if strcmp(method, 'greedy')
                [st, moves, n_eval] = greedy_gain(ctx, st);
            else
                [st, moves, n_eval] = greedy_priority(ctx, st);
            end
            heur.Phase1Objective = f_phase1;
            heur.Moves = moves;
            heur.NodesChanged = nnz(st.pm ~= plan1_model | st.ph ~= plan1_host);
            heur.Evals = n_eval + 1;
            plan_model = st.pm;
            plan_host  = st.ph;

        case 'random'
            ctx = build_ctx(topo, org, requests, data_rate_values, omega, kpi_need, ...
                    accuracy_sign, f1_score_sign, accuracy_perf_weight, f1_perf_weight, ...
                    accuracy_values, f1_score_values, latency_values, cpu_consump_values, ...
                    sec_coverage_avail, objective_weights, omega_avail, kpi_ifc_mask, score_fn);
            [st, restarts] = random_plan(ctx, rng_seed);
            heur.Restarts = restarts;
            plan_model = st.pm;
            plan_host  = st.ph;
    end

    % ---------- full sol from the plan, and consistency checks ----------
    sol = baseline_score_plan(plan_model, plan_host, ...
            topo, org, requests, ...
            data_rate_values, omega, kpi_need, ...
            accuracy_sign, f1_score_sign, ...
            accuracy_perf_weight, f1_perf_weight, ...
            accuracy_values, f1_score_values, ...
            latency_values, cpu_consump_values, ...
            sec_coverage_avail, active_nodes, max_models_per_node, objective_weights, ...
            omega_avail, kpi_ifc_mask, struct('bandwidth', true));

    if ~isempty(st)
        % The search kept its own CPU and bandwidth books; they must equal the scorer's.
        if max(abs(st.cpu - sol.cpu_used_host)) > 1e-6
            error('baseline_heuristic:cpuMismatch', 'Search bookkeeping and scorer disagree on CPU load (max %.3g).', ...
                  max(abs(st.cpu - sol.cpu_used_host)));
        end
        if max(abs(st.bw - sol.bw_used(:))) > 1e-6
            error('baseline_heuristic:bwMismatch', 'Search bookkeeping and scorer disagree on link load (max %.3g).', ...
                  max(abs(st.bw - sol.bw_used(:))));
        end
    end
    if any(sol.cpu_used_host > topo.cpu_threshold(:) + 1e-6) || any(sol.bw_used(:) > topo.bw_threshold(:) + 1e-6)
        error('baseline_heuristic:capacityViolated', '%s produced a plan that exceeds a CPU or bandwidth capacity.', method);
    end
    if any(sum(sol.X_bin, 1) > 1)
        error('baseline_heuristic:modelCapViolated', '%s produced a plan with more than one model on a host.', method);
    end
    if ~sol.fallback_ok
        error('baseline_heuristic:fallbackViolated', '%s produced a plan that breaks a fallback threshold.', method);
    end

    sol.solve_time = toc(t_start);
    sol.heur = heur;
end


% =============================== local functions ===============================

function ctx = build_ctx(topo, org, requests, data_rate_values, omega, kpi_need, ...
        accuracy_sign, f1_score_sign, accuracy_perf_weight, f1_perf_weight, ...
        accuracy_values, f1_score_values, latency_values, cpu_consump_values, ...
        sec_coverage_avail, objective_weights, omega_avail, kpi_ifc_mask, score_fn)
% Instance tables used by the search: per-node option lists (sorted best first),
% their bandwidth footprints, thresholds and capacities.

    N = topo.N;
    M = numel(accuracy_values);
    J = size(topo.bw_threshold, 3);
    D = size(omega, 2);
    R = numel(requests.value);
    tol = 1e-9;                         % threshold comparisons (same value in baseline_score_plan.m)

    acc = accuracy_values(:);
    f1  = f1_score_values(:);
    cpu = cpu_consump_values(:);
    sa  = accuracy_sign;
    sf  = f1_score_sign;
    w   = objective_weights(:);
    lvl = topo.level(:);                % 1 = Non-RT, 2 = Near-RT, 3 = CU, 4 = DU

    % Node score of a model: its contribution to the objective when it covers one node
    % (the request term is not part of it). Depends on the model only, not on the host.
    score_m = w(2) * (accuracy_perf_weight * sa * acc + f1_perf_weight * sf * f1) - w(3) * cpu;    % M x 1

    % Options (model, host, covered): eligible, and meeting the covered node's fallback thresholds.
    sec  = sec_coverage_avail > 0.5;                                              % M x N x N
    ok_a = sa * (acc - reshape(org.accuracy_threshold(:), 1, N)) >= -tol;         % M x N (model, covered)
    ok_f = sf * (f1  - reshape(org.f1_threshold(:),       1, N)) >= -tol;         % M x N
    ok_l = latency_values <= reshape(org.latency_threshold(:), 1, 1, N) + tol;    % M x N x N (model, host, covered)
    cand3 = sec & reshape(ok_a & ok_f, [M 1 N]) & ok_l;

    % A (model, host) pair is usable only if it could also cover the host itself.
    usable = false(M, N);
    for h = 1:N
        usable(:, h) = cand3(:, h, h);
    end
    cand3 = cand3 & usable;                                                       % expands over the covered dimension

    % Rate each model asks of source d on interface j (as in the bandwidth rows of solve_milp).
    MK = data_rate_values .* double(kpi_need);                                    % M x K
    Bj = zeros(M, D, J);
    for j = 1:J
        mask_j = double(kpi_ifc_mask(:, j)).';                                    % 1 x K
        Bj(:, :, j) = (MK .* mask_j) * omega;
    end

    cm = cell(N, 1);  ch = cell(N, 1);  cs = cell(N, 1);
    cacc = cell(N, 1);  cf1 = cell(N, 1);  clat = cell(N, 1);
    cbi = cell(N, 1);  cbv = cell(N, 1);
    cid = zeros(M, N, N);               % cid(m,h,n) = position of (m,h) in node n's list, 0 if not an option
    for n = 1:N
        [mm, hh] = find(cand3(:, :, n));
        if isempty(mm)
            error('baseline_heuristic:noOption', 'Node %d has no admissible option.', n);
        end
        s = score_m(mm);
        [~, ord] = sortrows([-s, double(hh ~= n), lvl(hh), mm]);   % best score first; ties: self, higher tier, lower model index
        mm = mm(ord);  hh = hh(ord);  s = s(ord);
        K = numel(mm);
        cm{n} = mm;  ch{n} = hh;  cs{n} = s;
        cacc{n} = acc(mm);
        cf1{n}  = f1(mm);
        clat{n} = latency_values(sub2ind([M N], mm, hh));
        cbi{n} = cell(K, 1);
        cbv{n} = cell(K, 1);
        for k = 1:K
            cid(mm(k), hh(k), n) = k;
            idx = zeros(0, 1);
            val = zeros(0, 1);
            if omega_avail(n, hh(k))
                for j = 1:J
                    rate = Bj(mm(k), n, j);
                    if rate ~= 0
                        lk  = find(topo.sigma(:, :, j, n, hh(k)));
                        idx = [idx; lk + (j - 1) * N * N];                        %#ok<AGROW>
                        val = [val; repmat(rate, numel(lk), 1)];                  %#ok<AGROW>
                    end
                end
            end
            cbi{n}{k} = idx;
            cbv{n}{k} = val;
        end
    end

    [~, order_tier] = sortrows([lvl, (1:N).']);

    ctx = struct();
    ctx.N = N;  ctx.M = M;  ctx.R = R;
    ctx.tol = tol;
    ctx.gain_tol = 1e-9;                % smallest objective gain that justifies a change
    ctx.exchange = false;               % set by the caller: try to make room on full hosts (fix_node_exchange)
    ctx.sa = sa;  ctx.sf = sf;
    ctx.acc = acc;  ctx.f1 = f1;  ctx.cpu = cpu;  ctx.latv = latency_values;
    ctx.cm = cm;  ctx.ch = ch;  ctx.cs = cs;
    ctx.cacc = cacc;  ctx.cf1 = cf1;  ctx.clat = clat;
    ctx.cbi = cbi;  ctx.cbv = cbv;
    ctx.cid = cid;
    ctx.cpucap = topo.cpu_threshold(:);
    ctx.bwcap  = topo.bw_threshold(:);               % ordered (from, to, interface) like the link loads
    ctx.NL = N * N * J;
    ctx.acc_req = requests.acc_threshold;
    ctx.f1_req  = requests.f1_threshold;
    ctx.lat_req = requests.lat_threshold;
    ctx.value = requests.value(:);
    ctx.order_tier = order_tier;
    ctx.score = score_fn;
end


function st = empty_state(ctx)
% No node placed yet. The model of a host is the model of every node it serves.
    st.ph = zeros(ctx.N, 1);            % host of each node (0 = not placed)
    st.pm = zeros(ctx.N, 1);            % model of each node
    st.hm = zeros(ctx.N, 1);            % model run by each host (0 = none)
    st.hn = zeros(ctx.N, 1);            % number of nodes each host serves
    st.cpu = zeros(ctx.N, 1);           % CPU load of each host
    st.bw = zeros(ctx.NL, 1);           % load on each link
    st.frozen = false(ctx.N, 1);        % provider may no longer change
end


function s = release_node(ctx, s, n)
% Take node n off its current provider.
    h0 = s.ph(n);
    k0 = ctx.cid(s.pm(n), h0, n);
    s.cpu(h0) = s.cpu(h0) - ctx.cpu(s.pm(n));
    idx = ctx.cbi{n}{k0};
    if ~isempty(idx)
        s.bw(idx) = s.bw(idx) - ctx.cbv{n}{k0};
    end
    s.hn(h0) = s.hn(h0) - 1;
    if s.hn(h0) == 0
        s.hm(h0) = 0;
    end
    s.ph(n) = 0;
    s.pm(n) = 0;
end


function s = add_node(ctx, s, n, m, h)
% Place node n on model m at host h (the caller has checked that this is an option for n).
    k = ctx.cid(m, h, n);
    s.cpu(h) = s.cpu(h) + ctx.cpu(m);
    idx = ctx.cbi{n}{k};
    if ~isempty(idx)
        s.bw(idx) = s.bw(idx) + ctx.cbv{n}{k};
    end
    s.hn(h) = s.hn(h) + 1;
    s.hm(h) = m;
    s.ph(n) = h;
    s.pm(n) = m;
end


function [ok, out] = try_assign(ctx, st, n, m, h, allow_switch)
% Put node n on model m at host h. If the host already runs another model, that
% model may be switched for all its current users (allow_switch), provided none
% of them is frozen and (m, h) is an option for each. On success returns the new
% state; otherwise returns the state unchanged with ok = false.
    out = st;
    ok = false;
    if ctx.cid(m, h, n) == 0
        return
    end
    s = st;
    if s.ph(n) ~= 0
        s = release_node(ctx, s, n);
    end
    users = find(s.ph == h);
    if ~isempty(users) && s.hm(h) ~= m
        if ~allow_switch
            return
        end
        for u = users.'
            if s.frozen(u) || ctx.cid(m, h, u) == 0
                return
            end
        end
        for u = users.'
            s = release_node(ctx, s, u);
        end
        for u = users.'
            s = add_node(ctx, s, u, m, h);
        end
    end
    s = add_node(ctx, s, n, m, h);
    if s.cpu(h) > ctx.cpucap(h) + ctx.tol
        return
    end
    if any(s.bw > ctx.bwcap + ctx.tol)
        return
    end
    out = s;
    ok = true;
end


function [f, y] = eval_state(ctx, st)
% Objective and request status of a complete state.
    r = ctx.score(st.pm, st.ph);
    f = r.fval;
    y = r.y_bin;
end


function check_serves(y, r)
% A move built to serve request r must leave r served in the scorer's view;
% anything else means the search and the scorer disagree on a threshold.
    if y(r) < 0.5
        error('baseline_heuristic:moveNotServing', ...
              'A move built to serve request %d does not serve it (search and scorer disagree).', r);
    end
end


function bad = failing_nodes(ctx, st, r)
% Nodes whose current provider does not meet request r's thresholds.
    pm = st.pm;
    ll = ctx.latv(sub2ind([ctx.M ctx.N], pm, st.ph));
    ok = ctx.sa * (ctx.acc(pm) - ctx.acc_req(r, :).') >= -ctx.tol ...
       & ctx.sf * (ctx.f1(pm)  - ctx.f1_req(r, :).')  >= -ctx.tol ...
       & (ll(:) - ctx.lat_req(r, :).') <= ctx.tol;
    bad = find(~ok);
end


function ok = node_meets(ctx, st, n, r)
% Does node n's current provider meet request r's thresholds?
    m = st.pm(n);
    ok = ctx.sa * (ctx.acc(m) - ctx.acc_req(r, n)) >= -ctx.tol ...
       && ctx.sf * (ctx.f1(m)  - ctx.f1_req(r, n))  >= -ctx.tol ...
       && (ctx.latv(m, st.ph(n)) - ctx.lat_req(r, n)) <= ctx.tol;
end


function st = phase1_nodewise(ctx)
% Every node takes its best admissible option, ignoring requests. Nodes are taken
% tier by tier from the Non-RT RIC down, so a host's own node is placed before
% the nodes it could serve.
    st = empty_state(ctx);
    for n = ctx.order_tier.'
        placed = false;
        for k = 1:numel(ctx.cm{n})
            [ok, s2] = try_assign(ctx, st, n, ctx.cm{n}(k), ctx.ch{n}(k), false);
            if ok
                st = s2;
                placed = true;
                break
            end
        end
        if ~placed
            error('baseline_heuristic:deadEnd', 'No admissible option left for node %d in the first step.', n);
        end
    end
end


function [ok, s] = fix_node(ctx, s0, n, r)
% Give failing node n the best-scoring admissible option that meets request r,
% without breaking r at any other node that the change moves (users of a switched host).
% If no option can be taken and ctx.exchange is set, try to make room on a full host instead.
    ok = false;
    s = s0;
    if s0.frozen(n)
        return
    end
    meets = ctx.sa * (ctx.cacc{n} - ctx.acc_req(r, n)) >= -ctx.tol ...
          & ctx.sf * (ctx.cf1{n}  - ctx.f1_req(r, n))  >= -ctx.tol ...
          & (ctx.clat{n} - ctx.lat_req(r, n)) <= ctx.tol;
    for k = find(meets).'
        [ok_k, s1] = try_assign(ctx, s0, n, ctx.cm{n}(k), ctx.ch{n}(k), true);
        if ~ok_k
            continue
        end
        changed = find(s1.pm ~= s0.pm | s1.ph ~= s0.ph);
        good = true;
        for u = changed.'
            if u ~= n && ~node_meets(ctx, s1, u, r)
                good = false;
                break
            end
        end
        if ~good
            continue
        end
        s1.frozen(changed) = true;
        s = s1;
        ok = true;
        return
    end
    if ctx.exchange
        [ok, s] = fix_node_exchange(ctx, s0, n, r, meets);
    end
end


function [ok, s] = fix_node_exchange(ctx, s0, n, r, meets)
% Node n has no option that meets request r and can be taken as it stands. For an
% option (m, h) that meets r on a host that already runs m but has no room left, make
% room: one of the host's other users leaves for its own next-best admissible option
% that fits, and n takes the freed place. Users frozen by an applied change are never
% displaced. The displaced user and every other node the exchange moves must still
% meet r. Of all (option, displaced user) pairs the one with the best objective is
% kept, and the nodes it moves are frozen.
    ok = false;
    s = s0;
    best_f = -inf;
    best_s = [];
    best_changed = [];
    for k = find(meets).'
        m = ctx.cm{n}(k);
        h = ctx.ch{n}(k);
        if s0.hm(h) ~= m
            continue                    % the host runs another model: no place of model m to free
        end
        for u = find(s0.ph == h).'
            if u == n || s0.frozen(u)
                continue
            end
            s1 = release_node(ctx, s0, u);
            [ok1, s2] = try_assign(ctx, s1, n, m, h, false);
            if ~ok1
                continue                % still no room (for example a link on the path of n is full)
            end
            placed = false;
            s3 = s2;
            for q = 1:numel(ctx.cm{u})
                if ctx.cm{u}(q) == m && ctx.ch{u}(q) == h
                    continue            % not back into the place just freed
                end
                [ok2, s3] = try_assign(ctx, s2, u, ctx.cm{u}(q), ctx.ch{u}(q), false);
                if ok2
                    placed = true;
                    break
                end
            end
            if ~placed
                continue
            end
            changed = find(s3.pm ~= s0.pm | s3.ph ~= s0.ph);
            good = true;
            for w = changed.'
                if w ~= n && ~node_meets(ctx, s3, w, r)
                    good = false;
                    break
                end
            end
            if ~good
                continue
            end
            f3 = eval_state(ctx, s3);
            if f3 > best_f
                best_f = f3;
                best_s = s3;
                best_changed = changed;
            end
        end
    end
    if ~isempty(best_s)
        best_s.frozen(best_changed) = true;
        s = best_s;
        ok = true;
    end
end


function [ok, s] = build_move(ctx, st, r)
% The cheapest set of provider changes that serves request r from state st:
% every failing node, in index order, gets its best admissible option meeting r.
% ok = false if some node cannot be fixed (frozen, no option, capacity).
    ok = false;
    s = st;
    todo = failing_nodes(ctx, st, r);
    if isempty(todo)
        return
    end
    for n = todo.'
        if node_meets(ctx, s, n, r)
            continue                    % already fixed by an earlier switch in this move
        end
        [done, s_next] = fix_node(ctx, s, n, r);
        if ~done
            s = st;
            return
        end
        s = s_next;
    end
    ok = true;
end


function [st, moves, n_eval] = greedy_gain(ctx, st)
% Repeatedly apply the single change with the largest positive objective gain.
    moves = 0;
    n_eval = 0;
    [f_cur, y_cur] = eval_state(ctx, st);
    while true
        best_gain = ctx.gain_tol;
        best_state = [];
        best_f = NaN;
        best_y = [];
        for r = find(y_cur < 0.5).'
            [ok, s2] = build_move(ctx, st, r);
            if ~ok
                continue
            end
            [f2, y2] = eval_state(ctx, s2);
            n_eval = n_eval + 1;
            check_serves(y2, r);
            if f2 - f_cur > best_gain + 1e-12       % ties go to the lower request index
                best_gain = f2 - f_cur;
                best_state = s2;
                best_f = f2;
                best_y = y2;
            end
        end
        if isempty(best_state)
            break
        end
        st = best_state;
        f_cur = best_f;
        y_cur = best_y;
        moves = moves + 1;
    end
end


function [st, moves, n_eval] = greedy_priority(ctx, st)
% One pass over the requests from the highest value down; apply a request's
% change when its gain is positive. A request skipped or blocked is not revisited.
    moves = 0;
    n_eval = 0;
    [~, order] = sortrows([-ctx.value, (1:ctx.R).']);
    [f_cur, y_cur] = eval_state(ctx, st);
    for r = order.'
        if y_cur(r) > 0.5
            continue
        end
        [ok, s2] = build_move(ctx, st, r);
        if ~ok
            continue
        end
        [f2, y2] = eval_state(ctx, s2);
        n_eval = n_eval + 1;
        check_serves(y2, r);
        if f2 - f_cur > ctx.gain_tol
            st = s2;
            f_cur = f2;
            y_cur = y2;
            moves = moves + 1;
        end
    end
end


function [st, restarts] = random_plan(ctx, rng_seed)
% Visit nodes in random order; each draws uniformly among its admissible options.
% A draw is abandoned (and repeated) only if some node is left without an option,
% which needs a host's CPU to be used up before the host's own node is placed.
    stream = RandStream('mt19937ar', 'Seed', mod(double(rng_seed) + 7919, 2^32 - 1));
    max_attempts = 200;
    for attempt = 1:max_attempts
        st = empty_state(ctx);
        order = randperm(stream, ctx.N);
        stuck = false;
        for n = order
            K = numel(ctx.cm{n});
            states = cell(K, 1);
            ok_k = false(K, 1);
            for k = 1:K
                [ok_k(k), states{k}] = try_assign(ctx, st, n, ctx.cm{n}(k), ctx.ch{n}(k), false);
            end
            pool = find(ok_k);
            if isempty(pool)
                stuck = true;
                break
            end
            st = states{pool(randi(stream, numel(pool)))};
        end
        if ~stuck
            restarts = attempt - 1;
            return
        end
    end
    error('baseline_heuristic:randomDeadEnd', 'random: no complete plan found in %d draws.', max_attempts);
end
