function success = safe_append_table_csv(log_file, T, varargin)
% SAFE_APPEND_TABLE_CSV Safely appends a table to a CSV file with file locking.
%   success = safe_append_table_csv(log_file, T) appends table T to log_file.
%   Uses a lock directory to serialize concurrent writers.
%   Optional name-value flags:
%     'Verify'     (default: true) — check the newly appended row exists.
%     'MaxRetries' (default: 60)  — number of lock acquisition attempts.
%     'PauseBase'  (default: 0.05) — base pause for jittered backoff.
%     'Verbose'    (default: false) — emit diagnostic traces.
%
% Returns:
%   success – true if write (and optional verification) succeeded.
% ------------------------------------------------------------------------------

    % Validate inputs
    assert(ischar(log_file) || isstring(log_file), ...
        "log_file must be a character vector or string.");
    if ~istable(T)
        error("Second argument must be a table.");
    end

    % Parse options
    p = inputParser;
    addParameter(p, 'Verify', true, @(x) isscalar(x) && (islogical(x) || (isnumeric(x) && (x==0||x==1))));
    addParameter(p, 'MaxRetries', 60, @(x) isnumeric(x) && isscalar(x) && x>0);
    addParameter(p, 'PauseBase', 0.05, @(x) isnumeric(x) && isscalar(x) && x>=0);
    addParameter(p, 'Verbose', false, @(x) isscalar(x) && (islogical(x)||isnumeric(x)));
    parse(p, varargin{:});
    verify      = logical(p.Results.Verify);
    max_retries = p.Results.MaxRetries;
    pause_base  = p.Results.PauseBase;
    verbose     = logical(p.Results.Verbose);

    success = false;
    lock_dir = [char(log_file), '.lock'];

    % Prepare a small token from the first variable for lightweight verify
    firstVar = T.Properties.VariableNames{1};
    try
        v = T.(firstVar);
        if isstring(v) || ischar(v)
            token = char(v(1));
        elseif isnumeric(v) || islogical(v)
            token = num2str(v(1));
        else
            token = string(v(1));
        end
    catch
        token = "";
    end

    backoff = pause_base;
    max_backoff = 0.5;

    for attempt = 1:max_retries
        if verbose
            fprintf("[PID=%d] attempt %d: mkdir('%s') backoff=%.3f\n", ...
                feature('getpid'), attempt, lock_dir, backoff);
        end

        % 1) acquire the lock directory atomically
        % NOTE: MATLAB's mkdir() returns status=1 (success) both when it
        % creates the directory fresh AND when the directory already
        % exists (msgid 'MATLAB:MKDIR:DirectoryExists') -- unlike the POSIX
        % mkdir() syscall, "the directory exists" counts as success, not
        % failure. Checking `got` alone therefore cannot distinguish
        % "I just acquired the lock" from "someone else already holds it" --
        % both return got=1. Must also check msgid is empty (fresh
        % creation) to know we actually won the race.
        [got,~,msgid] = mkdir(lock_dir);
        acquired = got && isempty(msgid);
        if acquired && isfolder(lock_dir)
            pause(0.01);  % let FS catch up
            if verbose
                fprintf("[PID=%d] acquired lock '%s'\n", feature('getpid'), lock_dir);
            end
            cleaner = onCleanup(@() safe_rmdir(lock_dir));

            % 2) decide header vs append _inside_ the lock
            write_new = ~isfile(log_file) || dir(log_file).bytes==0;

            try
                if write_new
                    % atomic header bootstrap:
                    tmp = sprintf("%s.tmp.%d.csv", log_file, feature('getpid'));
                    writetable(T, tmp);                       % writes header+this row
                    movefile(tmp, log_file, 'f');             % atomic rename
                else
                    writetable(T, log_file, ...
                        'WriteMode','append', ...
                        'WriteVariableNames',false);
                end
            catch ME
                warning("Write error on %s (attempt %d): %s", ...
                    log_file, attempt, ME.message);
                clear cleaner;
                pause(backoff * (0.8 + 0.4*rand()));
                backoff = min(backoff*1.6, max_backoff);
                continue;
            end

            % 3) optional lightweight verification
            if verify && token~=""
                try
                    L = readlines(log_file);
                    L = L(strlength(strtrim(L))>0);
                    if contains(L(end), token)
                        success = true;
                    else
                        warning("Verify failed: token '%s' missing in last line", token);
                        success = false;
                    end
                catch
                    % if read fails, trust the write
                    success = true;
                end
            else
                success = true;
            end

            clear cleaner;
            break;
        else
            if verbose
                fprintf("[PID=%d] lock busy; backing off=%.3f\n", feature('getpid'), backoff);
            end
            pause(backoff * (0.8 + 0.4*rand()));
            backoff = min(backoff*1.6, max_backoff);
        end
    end

    % 4) fallback if still unsuccessful
    if ~success
        warning("Could not write/verify %s after %d attempts", log_file, max_retries);
        try
            ts = char(datetime("now","Format","yyyyMMdd_HHmmss_SSS"));
            fb = sprintf('%s.failed.%s.%d.csv', log_file, ts, feature('getpid'));
            writetable(T, fb);
            warning("Logged to fallback %s", fb);
        catch ME2
            warning(ME2.identifier, "Fallback write also failed: %s", ME2.message);
        end
    end
end

function safe_rmdir(dirpath)
% Quietly remove a lock directory (retry once).
    try
        if isfolder(dirpath)
            rmdir(dirpath,'s');
            if isfolder(dirpath)
                pause(0.02);
                rmdir(dirpath,'s');
            end
        end
    catch
        % suppress errors
    end
end
