function [unfulfilled_meets_latency_rate, unfulfilled_meets_accuracy_rate, ...
          unfulfilled_meets_f1_rate, unfulfilled_scoped_count] = ...
    calculate_satisfaction_rates(sol, requests, accuracy_sign, f1_score_sign)
%CALCULATE_SATISFACTION_RATES (scope-aware, MILP-faithful, single-selector)
%   For UNFULFILLED requests (y(r)=0) with a nonempty scope, check whether
%   the solver's REALIZED metrics at those scoped nodes already meet that
%   request's own (profile-sampled) threshold on each axis independently:
%       λ_acc (sol.lambda_accuracy), λ_f1 (sol.lambda_f1), ℓ_sel (sol.selected_latency)
%   against requests.acc_threshold/f1_threshold/lat_threshold, which are
%   populated at request-generation time and don't depend on y(r).
%
%   Why check the UNFULFILLED side, not the fulfilled side: for a FULFILLED
%   request, the solver's own threshold constraint (χ^θ λ_n^θ ≥ χ^θ
%   S_{r,n}^θ, applied at every scoped node whenever y_r=1) already forces
%   this to hold -- checking it back is a tautology, always 1.0 for any
%   feasible solve regardless of anything interesting about the instance
%   (empirically confirmed: identical to (RequestFulfillmentRate>0) in
%   every row of 16,500 real published results, zero exceptions). The
%   UNFULFILLED side has no such guarantee: nothing forces a denied
%   request's scoped nodes to clear its own bar, since the realized λ/
%   selected-latency there were shaped by whichever OTHER requests and
%   objective terms were actually active.
%
%   What a high/low rate here means: among denied requests, whether the
%   node-level SECURITY/LATENCY QUALITY was already there (denial came from
%   something else -- priority weighting, resource/model-cap contention,
%   bandwidth) versus the quality bar itself not being met anywhere.
%
%   IMPORTANT SCOPE LIMITATION -- do not over-read this: "already meets its
%   own threshold on this axis" is NOT a claim that forcing y_r=1 would
%   have been fully feasible. Other constraints (CPU capacity, bandwidth,
%   model-cap) at those same nodes could still have blocked serving it even
%   when this specific axis was already satisfied. This checks one axis in
%   isolation, not overall feasibility of flipping the decision.
%
%   Inputs:
%     sol                 – struct with fields:
%                             .y_bin (R×1)
%                             .lambda_accuracy (N×1)
%                             .lambda_f1 (N×1)
%                             .selected_latency (N×1)   % ← single-selector latency
%     requests            – struct with fields:
%                             .lat_threshold  (R×N)
%                             .acc_threshold  (R×N)
%                             .f1_threshold   (R×N)
%                             .scope_mask     (R×N logical)  % if absent → all nodes
%     accuracy_sign       – +1 for “higher is better”, −1 for “lower is better”
%     f1_score_sign       – +1 for “higher is better”, −1 for “lower is better”
%
%   Outputs:
%     unfulfilled_meets_latency_rate  – fraction of unfulfilled, nonempty-scope
%                                        requests where ALL scoped nodes already
%                                        satisfy the request's own latency threshold
%     unfulfilled_meets_accuracy_rate – same, for accuracy (signed rule)
%     unfulfilled_meets_f1_rate       – same, for F1 (signed rule)
%     unfulfilled_scoped_count        – the denominator (how many unfulfilled
%                                        requests had a nonempty scope) -- needed
%                                        alongside the rates so averaging across
%                                        seeds/runs doesn't silently weight a run
%                                        with 1 denied request the same as one
%                                        with 20
%
%   Notes:
%     • Only unfulfilled requests (y(r)=0) with a nonempty scope_mask row
%       contribute to the denominator; a fulfilled request or an empty-scope
%       row is skipped.
%     • Aggregation policy is set via AGGREGATOR below ('all' | 'any' | 'frac').
% ------------------------------------------------------------------------------

    tol = 1e-7;

    % -------- read solver outputs (realized metrics) --------
    assert(isfield(sol,'lambda_accuracy') && isfield(sol,'lambda_f1'), ...
        'sol must contain lambda_accuracy and lambda_f1');
    assert(isfield(sol,'selected_latency'), ...
        'sol must contain selected_latency (single-selector).');

    lamAcc = sol.lambda_accuracy(:);    % N×1
    lamF1  = sol.lambda_f1(:);          % N×1
    selLat = sol.selected_latency(:);   % N×1
    y      = sol.y_bin(:);              % R×1 (binary)

    % -------- thresholds --------
    acc_req = requests.acc_threshold;
    f1_req  = requests.f1_threshold;
    lat_req = requests.lat_threshold;

    [R, N] = size(acc_req);
    assert(isequal(size(f1_req), [R,N]) && isequal(size(lat_req), [R,N]), ...
        'requests.*_threshold must be R×N');

    % Scope (fallback = all nodes)
    if isfield(requests,'scope_mask') && ~isempty(requests.scope_mask)
        scope_mask = logical(requests.scope_mask);
        assert(isequal(size(scope_mask), [R,N]), 'scope_mask must be R×N');
    else
        scope_mask = true(R,N);
    end

    % Global signs (±1)
    if nargin < 3 || isempty(accuracy_sign), accuracy_sign = +1; end
    if nargin < 4 || isempty(f1_score_sign), f1_score_sign = +1; end
    sa = accuracy_sign;  assert(isscalar(sa) && ismember(sa,[-1,+1]), 'accuracy_sign must be ±1');
    sf = f1_score_sign;  assert(isscalar(sf) && ismember(sf,[-1,+1]), 'f1_score_sign must be ±1');

    % -------- aggregation policy (edit one line to change semantics) ----
    % 'all'  : request counts as "already meets" if ALL scoped nodes pass
    % 'any'  : request counts as "already meets" if ANY scoped node passes
    % 'frac' : average fraction of scoped nodes passing (then average across requests)
    AGGREGATOR = 'all';

    % -------- accumulate over UNFULFILLED requests -----------------------
    denom = 0;
    meet_lat = 0; meet_acc = 0; meet_f1 = 0;
    frac_lat_sum = 0; frac_acc_sum = 0; frac_f1_sum = 0;

    unfulfilled = find(y <= tol).';  % indices of y==0 (row vector for simple looping)
    for r = unfulfilled
        idx = find(scope_mask(r,:));
        if isempty(idx), continue; end
        denom = denom + 1;

        % Nodewise pass/fail against realized metrics, checked against THIS
        % request's own threshold even though it was denied (signed rules
        % for acc/F1). Same formula as the solver's own constraint would
        % apply if y_r were 1 -- nothing here forces it to hold.
        acc_ok = (sa * (lamAcc(idx) - acc_req(r,idx).')) >= -tol;
        f1_ok  = (sf * (lamF1(idx)  - f1_req(r,idx).'))  >= -tol;
        lat_ok = (selLat(idx) <= (lat_req(r,idx).' + tol));

        switch lower(AGGREGATOR)
            case 'all'
                meet_acc = meet_acc + all(acc_ok);
                meet_f1  = meet_f1  + all(f1_ok);
                meet_lat = meet_lat + all(lat_ok);
            case 'any'
                meet_acc = meet_acc + any(acc_ok);
                meet_f1  = meet_f1  + any(f1_ok);
                meet_lat = meet_lat + any(lat_ok);
            case 'frac'
                frac_acc_sum = frac_acc_sum + mean(acc_ok);
                frac_f1_sum  = frac_f1_sum  + mean(f1_ok);
                frac_lat_sum = frac_lat_sum + mean(lat_ok);
            otherwise
                error('Unknown AGGREGATOR "%s".', AGGREGATOR);
        end
    end

    unfulfilled_scoped_count = denom;

    % -------- finalize rates --------------------------------------------
    if denom == 0
        unfulfilled_meets_latency_rate  = 0;
        unfulfilled_meets_accuracy_rate = 0;
        unfulfilled_meets_f1_rate       = 0;
        return;
    end

    if strcmpi(AGGREGATOR,'frac')
        unfulfilled_meets_accuracy_rate = frac_acc_sum / denom;
        unfulfilled_meets_f1_rate       = frac_f1_sum  / denom;
        unfulfilled_meets_latency_rate  = frac_lat_sum / denom;
    else
        unfulfilled_meets_accuracy_rate = meet_acc / denom;
        unfulfilled_meets_f1_rate       = meet_f1  / denom;
        unfulfilled_meets_latency_rate  = meet_lat / denom;
    end
end
