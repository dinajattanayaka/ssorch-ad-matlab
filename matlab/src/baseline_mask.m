function sec_masked = baseline_mask(sec_coverage_avail, topo, baseline_method)
%BASELINE_MASK  Restrict the (model, host, covered) eligibility tensor for a baseline.
%
%   sec_masked = baseline_mask(sec_coverage_avail, topo, baseline_method)
%
%   sec_coverage_avail(m,host,n) == 1 says model m hosted at 'host' may cover
%   node n (topology reach AND the KPMs of node n reaching the host).
%   Every baseline below is the same joint optimization as SSOrch, run on a
%   *subset* of that eligibility tensor. Because solve_milp forces
%   alpha = X*sec, a masked tensor removes provider options without touching
%   any other constraint, so each solution of a masked problem is also a
%   feasible point of the unmasked problem once alpha is recomputed from the
%   unmasked tensor (the driver does that before running check_feasibility).
%
%   baseline_method (string/char):
%     "ssorch"            no restriction.
%     "edge_only"         every node protects itself: only host == covered
%                         stays eligible. The optimizer still chooses which
%                         model each node hosts (for example M1 or M2 at a DU).
%     "centralized_only"  no CU or DU hosting: only hosts in the Non-RT and
%                         Near-RT tiers stay eligible. The RIC nodes
%                         themselves can only be covered from their own tier
%                         anyway, so they self-cover. Can be infeasible: a
%                         Near-RT RIC cannot cover its whole subtree within
%                         its CPU capacity, and the overflow has to go to the
%                         Non-RT RIC, which the CU/DU latency fallbacks of
%                         some latency policies exclude.
%     "self_light"        every node hosts its own tier's native lightweight
%                         model (M1 at DUs, M3 at CUs, M5 at Near-RT RICs,
%                         M7 at the Non-RT RIC), a single candidate per node.
%                         This is also what a latency-first or nearest-node
%                         rule picks, because detection latency rises with
%                         the hosting tier and the lightweight model of a
%                         pair is the faster one. It is the cheapest
%                         self-hosted plan, but not always the cheapest
%                         plan: where a higher tier can cover a node with a
%                         cheaper model (CUs from the Non-RT RIC), a
%                         cost-minimizing placement is cheaper.
%     "self_heavy"        every node hosts its own tier's native heavyweight
%                         model (M2, M4, M6, M8), a single candidate per node.
%     "greedy", "greedy_priority", "greedy_priority_exchange", "random",
%     "rule_light", "rule_heavy"
%                         solver-free methods built by baseline_heuristic.m. They
%                         are not a restriction of the tensor: it is returned
%                         unchanged, and they prune their own options.
%
%   The catalog structure assumed for the two fixed rules is the one the
%   model catalog is built on: eight models, a lightweight and a heavyweight
%   model native to each tier (DU, CU, Near-RT RIC, Non-RT RIC).
%

    [M, N, N2] = size(sec_coverage_avail);
    assert(N == N2 && N == numel(topo.level), 'sec_coverage_avail must be M×N×N and match topo.level.');
    lvl = topo.level(:);            % 1=Non-RT, 2=Near-RT, 3=CU, 4=DU

    switch lower(string(baseline_method))
        case {"ssorch", "greedy", "greedy_priority", "greedy_priority_exchange", "random", "rule_light", "rule_heavy"}
            % SSOrch is unrestricted; the solver-free methods (baseline_heuristic.m)
            % take the full tensor and prune their own options.
            keep = true(M, N, N);

        case "edge_only"
            keep = repmat(reshape(eye(N) == 1, [1 N N]), [M 1 1]);

        case "centralized_only"
            keep = repmat(reshape(lvl <= 2, [1 N 1]), [M 1 N]);

        case {"self_light", "self_heavy"}
            assert(M == 8, 'self_light/self_heavy assume the eight-model catalog (lightweight/heavyweight pair per tier).');
            if lower(string(baseline_method)) == "self_light"
                native_model_of_tier = [7 5 3 1];      % tier 1..4 -> lightweight model
            else
                native_model_of_tier = [8 6 4 2];      % tier 1..4 -> heavyweight model
            end
            keep = false(M, N, N);
            for n = 1:N
                keep(native_model_of_tier(lvl(n)), n, n) = true;
            end

        otherwise
            error('baseline_mask:unknownMethod', ...
                  'Unknown baseline method "%s". Known: ssorch, edge_only, centralized_only, self_light, self_heavy, greedy, greedy_priority, greedy_priority_exchange, random, rule_light, rule_heavy.', ...
                  string(baseline_method));
    end

    sec_masked = sec_coverage_avail & keep;

    % Every node must keep at least one candidate under the fixed rules; for
    % the other restrictions an empty row is a legitimate outcome (the solver
    % then reports infeasibility), so it is not an error there.
    if any(lower(string(baseline_method)) == ["self_light", "self_heavy"])
        n_left = squeeze(sum(sum(sec_masked, 1), 2));
        assert(all(n_left == 1), ...
            'baseline_mask: %s must leave exactly one candidate per node (catalog or coverage rules changed?).', string(baseline_method));
    end
end
