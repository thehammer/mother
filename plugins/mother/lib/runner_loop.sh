# runner_loop.sh — is mother-runner's main loop actually ticking?
# shellcheck shell=bash
#
# Sourced by lib/status_line.sh and lib/attention.sh (and through them by bin/mother and
# bin/mother-runner). Does not set shell options; inherits `set -u` from the caller.
#
# The runner's `_loop` writes two files in $RUNNER_DIR:
#   loop-phase     one line: <phase> <epoch> <budget_s> <poll_s> <stall_secs> [<not_ticking_s>]
#                  rewritten before each step (a single small `>` write, no fork; a reader that catches
#                  it mid-write sees an empty or short line and reports "unknown" for that read)
#   loop-tick.ts   <epoch> at the end of every full iteration
# The loop is STALLED when the runner pid is alive and the current phase has run longer than
# stall_secs + budget_s (budget_s is the step's own declared bound, 0 for steps with none).
# It is NOT TICKING when it is stalled, or when the last full iteration is older than not_ticking_s AND the
# step in progress has outrun its own bound by not_ticking_s too. not_ticking_s is the marker's 6th field,
# else MOTHER_RUNNER_NOT_TICKING_SECS, else max(3 * poll_s, 60): an ordinary unbudgeted step (a 20 s limiter
# tick, a slow gh) is slow, not wedged. Every surface (mother list, mother status, mother doctor, the
# status-lines file) reads RL_NOT_TICKING from this one function, so they cannot disagree.
#
# HARD RULE: a pure read, no writes, no forks on the hot path (mother_runner_loop_read). It runs once per
# job in the status line derivation.
#
#   mother_runner_loop_read [<now_epoch>]   sets RL_STATE (healthy|stalled|not_running|unknown), RL_PHASE,
#       RL_PHASE_AGE, RL_BUDGET, RL_TICK_AGE (-1 = no tick yet), RL_POLL, RL_STALL_SECS, RL_PID,
#       RL_NOT_TICKING (1|0), RL_SLACK (the not-ticking slack in seconds), RL_PHASE_SINCE (the step's start epoch)
#   mother_runner_loop_not_ticking [<now>]   0 when a waiting job should say "the runner loop is not ticking"
#   mother_runner_loop_json [<now>]          the `runner_loop` object of `mother status --format json`
#   mother_runner_loop_text [<now>]          the `runner loop: ...` line of `mother status` / `mother doctor`
#   mother_stall_watchdog_state              alive|not_running (the watchdog's pid file names a live process
#                                            with the recorded start time)

_rl_int() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac; return 0; }

mother_runner_loop_read() {
    local now="${1:-}" dir="${RUNNER_DIR:-/nonexistent}" pid="" p="" e="" b="" pl="" ss="" nt="" t=""
    RL_STATE=unknown RL_PHASE="" RL_PHASE_AGE=-1 RL_BUDGET=0 RL_TICK_AGE=-1 RL_POLL=2
    RL_STALL_SECS="${MOTHER_RUNNER_STALL_SECS:-180}" RL_PID="" RL_NOT_TICKING=0 RL_SLACK=60 RL_PHASE_SINCE=0
    _rl_int "$now" || now=$(date +%s)
    [ -r "$dir/runner.pid" ] && read -r pid < "$dir/runner.pid" 2>/dev/null
    if ! _rl_int "$pid" || ! kill -0 "$pid" 2>/dev/null; then
        RL_STATE=not_running
        return 0
    fi
    RL_PID="$pid"
    [ -r "$dir/loop-tick.ts" ] && read -r t < "$dir/loop-tick.ts" 2>/dev/null
    _rl_int "$t" && RL_TICK_AGE=$((now - t))
    [ -r "$dir/loop-phase" ] || return 0
    read -r p e b pl ss nt _ < "$dir/loop-phase" 2>/dev/null
    [ -n "$p" ] && _rl_int "$e" || return 0
    _rl_int "$b" || b=0
    _rl_int "$pl" && RL_POLL="$pl"
    _rl_int "$ss" && RL_STALL_SECS="$ss"
    if _rl_int "$nt"; then
        RL_SLACK="$nt"
    elif _rl_int "${MOTHER_RUNNER_NOT_TICKING_SECS:-}"; then
        RL_SLACK="$MOTHER_RUNNER_NOT_TICKING_SECS"
    else
        RL_SLACK=$((3 * RL_POLL)); [ "$RL_SLACK" -ge 60 ] || RL_SLACK=60
    fi
    RL_PHASE="$p" RL_BUDGET="$b" RL_PHASE_AGE=$((now - e)) RL_PHASE_SINCE="$e"
    [ "$RL_PHASE_AGE" -ge 0 ] || RL_PHASE_AGE=0
    if [ "$RL_PHASE_AGE" -gt $((RL_STALL_SECS + b)) ]; then
        RL_STATE=stalled RL_NOT_TICKING=1
    else
        RL_STATE=healthy
        [ "$RL_TICK_AGE" -gt "$RL_SLACK" ] && [ "$RL_PHASE_AGE" -gt $((b + RL_SLACK)) ] && RL_NOT_TICKING=1
    fi
    return 0
}

# 0 when a ready/queued job should say "the runner loop is not ticking" (RL_NOT_TICKING, see the header).
mother_runner_loop_not_ticking() {
    mother_runner_loop_read "${1:-}"
    [ "$RL_NOT_TICKING" = 1 ]
}

# Diagnostics bundle of the current stall episode (written by the watchdog), or "". A marker left by an
# earlier episode (another stuck step) is not this one's.
_rl_diagnostics() {
    local f="${RUNNER_DIR:-/nonexistent}/runner-stalled.json"
    [ "$RL_STATE" = stalled ] && [ -r "$f" ] || return 0
    jq -r --argjson ps "$RL_PHASE_SINCE" 'if .phase_since == $ps then .bundle // "" else "" end' "$f" 2>/dev/null || true
}

# alive | not_running: the watchdog's pid file ("<pid> <lstart>") names a live process with that start time.
mother_stall_watchdog_state() {
    local f="${RUNNER_DIR:-/nonexistent}/stall-watchdog.pid" pid="" rec="" have
    [ -r "$f" ] && read -r pid rec < "$f" 2>/dev/null
    if _rl_int "$pid" && [ -n "$rec" ] && kill -0 "$pid" 2>/dev/null; then
        have=$(ps -o lstart= -p "$pid" 2>/dev/null | tr -s ' ' | sed 's/^ //; s/ $//')
        [ "$have" = "$rec" ] && { echo alive; return 0; }
    fi
    echo not_running
}

# The newest runner_stalled episode recorded in runner-events.jsonl as {ts, phase, stalled_s, bundle}, or null.
_rl_last_stall_json() {
    local f="${RUNNER_DIR:-/nonexistent}/runner-events.jsonl" line
    [ -r "$f" ] || { echo null; return 0; }
    line=$(tail -n 200 "$f" 2>/dev/null | grep -F '"kind":"runner_stalled"' | tail -n 1)
    [ -n "$line" ] || { echo null; return 0; }
    printf '%s' "$line" | jq -c '{ts, phase: .detail.phase, stalled_s: .detail.stalled_s, bundle: .detail.bundle}' 2>/dev/null \
        || echo null
}

mother_runner_loop_json() {
    mother_runner_loop_read "${1:-}"
    local diag last wd
    diag=$(_rl_diagnostics)
    last=$(_rl_last_stall_json)
    wd=$(mother_stall_watchdog_state)
    jq -nc --arg state "$RL_STATE" --arg phase "$RL_PHASE" --argjson age "$RL_PHASE_AGE" \
        --argjson budget "$RL_BUDGET" --argjson tick "$RL_TICK_AGE" --argjson ss "$RL_STALL_SECS" \
        --arg diag "$diag" --arg pid "$RL_PID" --argjson nt "$RL_NOT_TICKING" --argjson slack "$RL_SLACK" \
        --arg wd "$wd" --argjson last "${last:-null}" '
        {state: $state,
         phase: (if $phase == "" then null else $phase end),
         phase_age_s: (if $age < 0 then null else $age end),
         phase_budget_s: $budget,
         last_tick_age_s: (if $tick < 0 then null else $tick end),
         stall_secs: $ss,
         not_ticking: ($nt == 1),
         not_ticking_secs: $slack,
         diagnostics: (if $diag == "" then null else $diag end),
         runner_pid: (if $pid == "" then null else ($pid | tonumber) end),
         watchdog: $wd,
         last_stall: $last}'
}

# The `runner loop:` line (plus `last stall:` when one is recorded). RL_STATE stays set for the caller.
mother_runner_loop_text() {
    mother_runner_loop_read "${1:-}"
    local tick="no full iteration yet" last
    [ "$RL_TICK_AGE" -ge 0 ] && tick="last tick ${RL_TICK_AGE}s ago"
    case "$RL_STATE" in
        not_running) echo "runner loop: not running" ;;
        unknown) echo "runner loop: unknown (runner pid $RL_PID writes no loop-phase marker; restart it to pick up this version)" ;;
        stalled)
            local diag; diag=$(_rl_diagnostics)
            echo "runner loop: STALLED in $RL_PHASE for ${RL_PHASE_AGE}s (diagnostics: ${diag:-none yet, the watchdog writes one within ${MOTHER_RUNNER_STALL_CHECK_SECS:-30}s})" ;;
        *)
            if [ "$RL_NOT_TICKING" = 1 ]; then
                echo "runner loop: not ticking (phase $RL_PHASE for ${RL_PHASE_AGE}s, $tick; reported as stalled after $((RL_STALL_SECS + RL_BUDGET))s)"
            else
                echo "runner loop: healthy (phase $RL_PHASE, $tick)"
            fi ;;
    esac
    last=$(_rl_last_stall_json)
    [ "$last" = null ] || printf '%s' "$last" | jq -r '"last stall: \(.ts) in \(.phase) for \(.stalled_s)s (\(.bundle))"' 2>/dev/null
    return 0
}
