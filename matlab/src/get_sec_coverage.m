function sec_coverage = get_sec_coverage(topo, M, flags)
%GET_SEC_COVERAGE  Build M×N×N binary coverage tensor with scenario gating
%
%   sec_coverage(m, n_host, n_cov) == 1  iff  "a model of index m placed at
%   host node n_host" is *eligible* to provide anomaly-detection coverage for
%   target node n_cov (before considering KPI availability or latency).
%
%   IMPORTANT LAYERS (orthogonal in your pipeline):
%     1) Geometry  → this function (who *could* ever cover whom)
%     2) Signals   → kpi_need + omega + sigma (who actually *sees* which KPIs)
%     3) Timing    → latency_range + request thresholds (who meets deadlines)
%
%   All models at a given host share the same coverage footprint; we broadcast
%   along the first index (m). If you later need model-specific footprints,
%   change the broadcast to per-model logic.
%
%   Levels: topo.level = 1: non-RT, 2: near-RT, 3: CU, 4: DU
%   Interfaces (topo.interfaces(:,:,j)):
%     j=1 → E2    (near-RT <-> CU/DU)
%     j=2 → A1    (non-RT <-> near-RT)         [not used for coverage here]
%     j=3 → O1    (non-RT <-> everyone)        [not used for coverage here]
%     j=4 → F1    (CU <-> DU)
%
%   Gating flags (scenario-level; all default to legacy behavior if omitted):
%     flags.allow_cu_cover_du         (logical) default=false
%       If true: a CU host covers itself + its directly attached DUs (via F1).
%       If false: a CU covers only itself.
%
%     flags.allow_nrt_cover_cu_du     (logical) default=true  (legacy)
%       If true: a near-RT host covers itself + its E2 neighbors (CUs & DUs).
%       If false: near-RT covers only itself.
%
%     flags.allow_nonrt_cover_cu_du   (logical) default=true  (legacy)
%       If true: a non-RT host covers ALL nodes.
%       If false: non-RT covers only NON-RT and NEAR-RT nodes (levels 1 & 2),
%                i.e., it cannot cover CU/DU in this scenario.
%                (Tighten to self-only if you prefer; see comment below.)
% ------------------------------------------------------------------------------

  % ---------- basic validation (keeps surprises away) ----------
  assert(isstruct(topo) && isfield(topo,'level') && isfield(topo,'interfaces'), ...
    'topo must have fields .level and .interfaces');
  N = numel(topo.level);                           % Number of nodes
  assert(N > 0 && M >= 1, 'N and M must be positive.');
  % Validate dims via size(A,k) rather than the multi-output size(A): MATLAB
  % drops a trailing singleton dimension from the latter, so an N×N×1 array
  % (a valid single-interface topology) would otherwise fail numel(size)==3.
  assert(ndims(topo.interfaces) <= 3 && size(topo.interfaces,1) == N && size(topo.interfaces,2) == N, ...
    'topo.interfaces must be N×N×J (adjacency per interface).');
  J = size(topo.interfaces, 3);
  assert(J >= 1, 'Expected at least one interface type; E2 is j=1.');
  if J < 4
      % We can still operate (CU will fall back to self-only) but warn once.
      warning('get_sec_coverage:missingF1', ...
          'F1 (j=4) adjacency not present (J=%d). CU→DU coverage, if enabled, will be limited.', J);
  end

  % ---------- defaults for flags (legacy behavior if not provided) ----------
  if nargin < 3 || isempty(flags), flags = struct(); end
  if ~isfield(flags, 'allow_cu_cover_du'),       flags.allow_cu_cover_du       = false; end
  if ~isfield(flags, 'allow_nrt_cover_cu_du'),   flags.allow_nrt_cover_cu_du   = true;  end
  if ~isfield(flags, 'allow_nonrt_cover_cu_du'), flags.allow_nonrt_cover_cu_du = true;  end

  % ---------- pre-extract for clarity & speed ----------
  lvl = topo.level(:);                 % N×1 levels
  e2  = logical(topo.interfaces(:,:,1));     % E2 adjacency (near-RT <-> CU/DU)
  f1  = (J >= 4) && ~isempty(topo.interfaces(:,:,4));
  if f1
      f1 = logical(topo.interfaces(:,:,4));  % F1 adjacency (CU <-> DU)
  else
      f1 = false(N,N);                       % no F1 available: treat as zero matrix
  end

  % ---------- preallocate (logical saves memory vs double) ----------
  sec_coverage = false(M, N, N);

  % ---------- build per-host coverage sets with gating ----------
  for n = 1:N
    switch lvl(n)
      case 1  % Non-RT host
        if flags.allow_nonrt_cover_cu_du
            coverable = 1:N;                                 % cover ALL nodes
        else
            % Gate CU/DU: allow only self & near-RT (levels 1 & 2).
            % If you prefer *self only*, replace the next line by: coverable = n;
            coverable = find(lvl <= 2);
        end

      case 2  % Near-RT host
        if flags.allow_nrt_cover_cu_du
            % Near-RT covers itself + E2-attached CUs & DUs (subtree)
            nbrs = find(e2(n, :));                 % E2 neighbors
            if ~isempty(nbrs)
                isCUorDU = (lvl(nbrs) == 3) | (lvl(nbrs) == 4);
                coverable = unique([n, nbrs(isCUorDU)]);
            else
                coverable = n;                     % no E2 neighbors: self only
            end
        else
            coverable = n;                         % gated to self only
        end

      case 3  % CU host
        if flags.allow_cu_cover_du && any(f1(n,:))
            % CU covers itself + its directly attached DUs via F1
            nbrs = find(f1(n, :));
            dus  = nbrs(lvl(nbrs) == 4);
            if isempty(dus)
                coverable = n;                     % no attached DUs found
            else
                coverable = unique([n, dus]);
            end
        else
            coverable = n;                         % gated to self only
        end

      case 4  % DU host
        coverable = n;                             % DU always self only

      otherwise
        error('Unknown level code %d at node %d.', lvl(n), n);
    end

    % Broadcast the footprint to all models m at host n
    sec_coverage(:, n, coverable) = true;
  end
end
