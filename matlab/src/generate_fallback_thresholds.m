function org = generate_fallback_thresholds(topo, fallback_profile)
%GENERATE_FALLBACK_THRESHOLDS Assign a single deterministic fallback profile to all nodes.
%
%   org = GENERATE_FALLBACK_THRESHOLDS(topo, fallback_profile)
%
%   Assumptions
%     - Level codes: 1=nonRT, 2=nearRT, 3=CU, 4=DU.
%     - fallback_profile.latencyRanges is a scalar (same for all levels)
%       or a 4-element vector in the order [nonRT, nearRT, CU, DU].
%
%   Inputs
%     topo.N      (scalar) number of nodes
%     topo.level  (N×1 int in {1,2,3,4})
%
%     fallback_profile struct with fields:
%       .latencyRanges  (scalar or 4×1/1×4 numeric, nonnegative)
%       .accRange       (scalar in [0,1])
%       .f1Range        (scalar in [0,1])
%       .name           (optional) char/string
%
%   Output
%     org struct with:
%       .latency_threshold   (N×1)
%       .accuracy_threshold  (N×1)
%       .f1_threshold        (N×1)
%       .nodeProfileIdx      (N×1) = 1 for all nodes
%       .profile_name        (string)
% ------------------------------------------------------------------------------

    arguments
        topo (1,1) struct
        fallback_profile (1,1) struct
    end

    % --- basic required fields ---
    if ~isfield(topo,'N') || ~isfield(topo,'level')
        error('generate_fallback_thresholds:MissingField', ...
              'topo must contain fields N and level.');
    end
    if ~all(isfield(fallback_profile, {'latencyRanges','accRange','f1Range'}))
        error('generate_fallback_thresholds:MissingField', ...
              'fallback_profile must contain latencyRanges, accRange, f1Range.');
    end

    % --- validate topo ---
    N   = topo.N;
    lvl = topo.level(:);
    validateattributes(N,   {'numeric'},{'scalar','real','finite','integer','>=',0}, mfilename, 'topo.N');
    validateattributes(lvl, {'numeric'},{'vector','numel',N,'integer','>=',1,'<=',4}, mfilename, 'topo.level');

    % --- normalize latency vector (scalar or 4 elements) ---
    lat = fallback_profile.latencyRanges;
    validateattributes(lat, {'numeric'},{'real','finite','nonnegative'}, mfilename, 'fallback_profile.latencyRanges');
    lat = lat(:);
    if isscalar(lat)
        lat = repmat(lat, 4, 1);     % same latency for all levels
    elseif numel(lat) ~= 4
        error('%s: latencyRanges must be scalar or have 4 elements [nonRT, nearRT, CU, DU].', mfilename);
    end

    % --- accuracy / f1 (scalars in [0,1]) ---
    acc = fallback_profile.accRange;
    f1  = fallback_profile.f1Range;
    validateattributes(acc, {'numeric'},{'scalar','real','finite','>=',0,'<=',1}, mfilename, 'fallback_profile.accRange');
    validateattributes(f1,  {'numeric'},{'scalar','real','finite','>=',0,'<=',1}, mfilename, 'fallback_profile.f1Range');

    % --- build outputs (vectorized) ---
    org = struct();
    org.latency_threshold  = lat(lvl);           % per-node via level mapping
    org.accuracy_threshold = repmat(acc, N, 1);  % same for all nodes
    org.f1_threshold       = repmat(f1,  N, 1);  % same for all nodes
    org.nodeProfileIdx     = ones(N,1, 'like', lvl);  % single profile id = 1
    if isfield(fallback_profile,'name') && ~isempty(fallback_profile.name)
        org.profile_name = string(fallback_profile.name);
    else
        org.profile_name = "Default-Fallback";
    end
end
