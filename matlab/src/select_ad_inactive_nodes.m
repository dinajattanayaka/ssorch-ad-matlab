function [active_nodes, inactive_ids] = select_ad_inactive_nodes(topo, frac, rngSeed, levels)
%SELECT_AD_INACTIVE_NODES  Choose the AD-inactive nodes of a run.
%
%   [active_nodes, inactive_ids] = SELECT_AD_INACTIVE_NODES(topo, frac, rngSeed)
%   [active_nodes, inactive_ids] = SELECT_AD_INACTIVE_NODES(topo, frac, rngSeed, levels)
%
%   An AD-inactive node cannot host a model before it is activated, but it
%   keeps its links, its children and its KPMs. So only the AD state of the
%   node changes here; the topology is not touched.
%
%   In every tier listed in levels, the same fraction frac of the tier's
%   nodes is AD-inactive. Each tier gets one random order per seed, and the
%   AD-inactive nodes are the first round(frac * n_tier) nodes of that
%   order. The order does not depend on frac, so the AD-inactive set at a
%   larger fraction contains the set at every smaller fraction (nested).
%
%   The draws use their own stream, RandStream('mrg32k3a', 'Seed', rngSeed),
%   with one substream per tier. The global stream (rng) is not used, so the
%   topology and the requests drawn from it stay those of the all-active
%   run of the same seed. With one substream per tier, a tier's order does
%   not depend on which other tiers are listed.
%
% Inputs
%   topo     struct with field level (N x 1, 1 = Non-RT, 2 = Near-RT, 3 = CU, 4 = DU)
%   frac     scalar in [0, 1]; frac * n_tier must be a whole number in each listed tier
%   rngSeed  the run's seed, an integer in [0, 2^32 - 1]
%   levels   tiers that can be AD-inactive (default [3 4], CUs and DUs)
%
% Outputs
%   active_nodes  N x 1 logical, false for the AD-inactive nodes
%   inactive_ids  1 x k sorted indices of the AD-inactive nodes
% ------------------------------------------------------------------------------

    if nargin < 4 || isempty(levels), levels = [3 4]; end

    level = topo.level(:);
    N = numel(level);

    if ~(isscalar(frac) && isfinite(frac) && frac >= 0 && frac <= 1)
        error('select_ad_inactive_nodes:frac', 'frac must be a scalar in [0, 1].');
    end
    if ~(isscalar(rngSeed) && isfinite(rngSeed) && rngSeed >= 0 && rngSeed < 2^32 ...
            && rngSeed == floor(rngSeed))
        error('select_ad_inactive_nodes:seed', 'rngSeed must be an integer in [0, 2^32 - 1].');
    end
    levels = unique(levels(:)).';
    if isempty(levels) || ~all(ismember(levels, 1:4))
        error('select_ad_inactive_nodes:levels', 'levels must be a non-empty subset of 1:4.');
    end

    active_nodes = true(N, 1);
    for L = levels
        idx = find(level == L);
        nL  = numel(idx);
        k   = round(frac * nL);
        if abs(frac * nL - k) > 1e-9
            error('select_ad_inactive_nodes:count', ...
                  'frac = %g gives %g of the %d nodes of tier %d, not a whole number.', ...
                  frac, frac * nL, nL, L);
        end
        if k == 0, continue; end
        s = RandStream('mrg32k3a', 'Seed', rngSeed);
        s.Substream = L;
        order = randperm(s, nL);
        active_nodes(idx(order(1:k))) = false;
    end

    inactive_ids = find(~active_nodes).';
end
