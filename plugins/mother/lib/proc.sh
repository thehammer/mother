#!/usr/bin/env bash
# proc.sh — process helpers shared by lib/rwx.sh and lib/preview.sh.
# Sourced under `set -u`, bash 3.2.

# mother_kill_tree <pid> — SIGKILL a background subshell and all its
# descendants (children first). Never fails.
mother_kill_tree() {
    local pid="$1" kid
    for kid in $(pgrep -P "$pid" 2>/dev/null); do
        mother_kill_tree "$kid"
    done
    kill -9 "$pid" 2>/dev/null
    return 0
}

# mother_watchdog_run <timeout_s> <state_prefix> <cwd> <cmd> [args...]
# Runs <cmd> as a direct background child of a subshell cd'd to <cwd>, with
# stdin from /dev/null and stdout/stderr discarded — the command (usually a
# shell function) redirects its own output to a FILE, never a pipe, so a stuck
# grandchild can't hold the caller's stdout open. The command's exit code goes
# to <state_prefix>.rc; if it outlives <timeout_s> the whole tree is killed and
# <state_prefix>.timeout is written. Sets (globals, no $(...) layer):
#   MOTHER_WD_OUTCOME   done | timeout | noresult (cd failed / killed externally)
#   MOTHER_WD_RC        the command's exit code (124 on timeout, 1 on noresult)
# Always returns 0. Cleans up its own state files.
# shellcheck disable=SC2034  # MOTHER_WD_* are outputs read by the callers
mother_watchdog_run() {
    local timeout="$1" prefix="$2" cwd="$3"
    shift 3
    rm -f "$prefix.timeout" "$prefix.rc"

    (
        cd "$cwd" 2>/dev/null || exit 126
        "$@"
        echo $? >"$prefix.rc"
    ) >/dev/null 2>&1 </dev/null &
    local probe_pid=$!
    # Watchdog (same background-race pattern as _docker_reachable in
    # teardown.sh). Its stdio is detached so the orphaned `sleep` can't pin a
    # $(...) capture open for the full timeout after it is reaped below.
    (
        sleep "$timeout"
        # A command that already finished is not timed out: only declare (and
        # enforce) a timeout when no .rc exists yet.
        [ -e "$prefix.rc" ] && exit 0
        : >"$prefix.timeout"
        mother_kill_tree "$probe_pid"
    ) >/dev/null 2>&1 </dev/null &
    local watchdog_pid=$!

    wait "$probe_pid" 2>/dev/null
    mother_kill_tree "$watchdog_pid"
    wait "$watchdog_pid" 2>/dev/null

    # .timeout wins: the watchdog only writes it when no .rc existed, i.e. the
    # command had not finished, and then kills the tree. A shell killed in that
    # tree can still write .rc on its way down (its child died first), so a
    # .rc next to a .timeout is never the command's real result. The rare
    # boundary case (finished between the check and the kill) resolves to
    # timeout, which callers treat as unavailable: fail-safe, never "passed".
    if [ -f "$prefix.timeout" ]; then
        MOTHER_WD_OUTCOME=timeout; MOTHER_WD_RC=124
    elif [ -f "$prefix.rc" ]; then
        MOTHER_WD_OUTCOME="done"
        MOTHER_WD_RC=$(cat "$prefix.rc" 2>/dev/null); MOTHER_WD_RC="${MOTHER_WD_RC:-1}"
    else
        MOTHER_WD_OUTCOME=noresult; MOTHER_WD_RC=1
    fi
    rm -f "$prefix.timeout" "$prefix.rc"
    return 0
}

# mother_proc_start <pid> — a token for the process's start time, used to tell a live process from a
# later one that reused its pid. Empty when the pid is gone. Its output is only ever compared with its
# own (never with mother-runner's _proc_start), so it is chosen to be exact and caller-independent:
#   Linux: `proc:<starttime>` from /proc/<pid>/stat (clock ticks since boot; read with builtins, no
#          fork). `ps -o lstart=` is NOT used there: procps derives it from now - uptime, so two calls
#          for the same live process can differ by a second.
#   macOS: `ps -o lstart=` with TZ and the locale pinned (lstart is local time in the caller's
#          TZ/LC_TIME, and a `TZ=UTC` in a Makefile must not make a live holder look reused),
#          whitespace-normalised.
mother_proc_start() {
    local s IFS=' '
    if [ -r "/proc/$1/stat" ]; then
        s=""
        IFS= read -r s <"/proc/$1/stat" 2>/dev/null
        IFS=' '
        if [ -n "$s" ]; then
            # Fields after the `(comm)` field (which may hold spaces): state is the 1st, starttime the 20th.
            # shellcheck disable=SC2086
            set -- ${s##*) }
            if [ $# -ge 20 ]; then
                printf 'proc:%s' "${20}"
                return 0
            fi
        fi
    fi
    s=$(TZ=UTC0 LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null) || return 0
    # One exec instead of ps|tr|sed: word splitting squeezes the space runs ps pads with (lstart holds
    # letters, digits, colons and spaces only, so nothing can glob).
    # shellcheck disable=SC2086
    set -- $s
    printf '%s' "$*"
}
