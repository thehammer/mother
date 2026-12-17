# runner_loop.sh — is mother-runner's main loop actually ticking?
# shellcheck shell=bash
#
# Sourced by lib/status_line.sh and lib/attention.sh (and through them by bin/mother and
# bin/mother-runner). Does not set shell options; inherits `set -u` from the caller.
#
# The runner's `_loop` writes two files in $RUNNER_DIR:
#   loop-phase     one line: <phase> <epoch> <budget_s> <poll_s> <stall_secs>
#                  rewritten before each step (a single small `>` write, no fork; a reader that catches
#                  it mid-write sees an empty or short line and reports "unknown" for that read)
#   loop-tick.ts   <epoch> at the end of every full iteration
# The loop is STALLED when the runner pid is alive and the current phase has run longer than
# stall_secs + budget_s (budget_s is the step's own declared bound, 0 for steps with none).
#
# HARD RULE: a pure read, no writes, no forks on the hot path (mother_runner_loop_read). It runs once per
# job in the status line derivation.
#
#   mother_runner_loop_read [<now_epoch>]   sets RL_STATE (healthy|stalled|not_running|unknown), RL_PHASE,
#       RL_PHASE_AGE, RL_BUDGET, RL_TICK_AGE (-1 = no tick yet), RL_POLL, RL_STALL_SECS, RL_PID
#   mother_runner_loop_not_ticking [<now>]   0 when a waiting job should say "the runner loop is not ticking"
#   mother_runner_loop_json [<now>]          the `runner_loop` object of `mother status --format json`
#   mother_runner_loop_text [<now>]          the `runner loop: ...` line of `mother status` / `mother doctor`

_rl_int() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac; return 0; }

mother_runner_loop_read() {
    local now="${1:-}" dir="${RUNNER_DIR:-/nonexistent}" pid="" p="" e="" b="" pl="" ss="" t=""
    RL_STATE=unknown RL_PHASE="" RL_PHASE_AGE=-1 RL_BUDGET=0 RL_TICK_AGE=-1 RL_POLL=2
    RL_STALL_SECS="${MOTHER_RUNNER_STALL_SECS:-180}" RL_PID=""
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
    read -r p e b pl ss < "$dir/loop-phase" 2>/dev/null
    [ -n "$p" ] && _rl_int "$e" || return 0
    _rl_int "$b" || b=0
    _rl_int "$pl" && RL_POLL="$pl"
    _rl_int "$ss" && RL_STALL_SECS="$ss"
    RL_PHASE="$p" RL_BUDGET="$b" RL_PHASE_AGE=$((now - e))
    [ "$RL_PHASE_AGE" -ge 0 ] || RL_PHASE_AGE=0
    if [ "$RL_PHASE_AGE" -gt $((RL_STALL_SECS + b)) ]; then
        RL_STATE=stalled
    else
        RL_STATE=healthy
    fi
}

# Not ticking = stalled, or the last full iteration is older than 3 poll intervals while the step in progress
# has also outrun its own bound by that much (a budgeted adherence review is slow, not wedged).
mother_runner_loop_not_ticking() {
    mother_runner_loop_read "${1:-}"
    case "$RL_STATE" in
        stalled) return 0 ;;
        healthy)
            local slack=$((3 * RL_POLL))
            [ "$RL_TICK_AGE" -gt "$slack" ] && [ "$RL_PHASE_AGE" -gt $((RL_BUDGET + slack)) ] && return 0 ;;
    esac
    return 1
}

# Diagnostics bundle of the current stall episode (written by the watchdog), or "".
_rl_diagnostics() {
    local f="${RUNNER_DIR:-/nonexistent}/runner-stalled.json"
    [ "$RL_STATE" = stalled ] && [ -r "$f" ] || return 0
    jq -r '.bundle // ""' "$f" 2>/dev/null || true
}

mother_runner_loop_json() {
    mother_runner_loop_read "${1:-}"
    local diag; diag=$(_rl_diagnostics)
    jq -nc --arg state "$RL_STATE" --arg phase "$RL_PHASE" --argjson age "$RL_PHASE_AGE" \
        --argjson budget "$RL_BUDGET" --argjson tick "$RL_TICK_AGE" --argjson ss "$RL_STALL_SECS" \
        --arg diag "$diag" --arg pid "$RL_PID" '
        {state: $state,
         phase: (if $phase == "" then null else $phase end),
         phase_age_s: (if $age < 0 then null else $age end),
         phase_budget_s: $budget,
         last_tick_age_s: (if $tick < 0 then null else $tick end),
         stall_secs: $ss,
         diagnostics: (if $diag == "" then null else $diag end),
         runner_pid: (if $pid == "" then null else ($pid | tonumber) end)}'
}

mother_runner_loop_text() {
    mother_runner_loop_read "${1:-}"
    local tick="no full iteration yet"
    [ "$RL_TICK_AGE" -ge 0 ] && tick="last tick ${RL_TICK_AGE}s ago"
    case "$RL_STATE" in
        not_running) echo "runner loop: not running" ;;
        unknown) echo "runner loop: unknown (runner pid $RL_PID writes no loop-phase marker; restart it to pick up this version)" ;;
        stalled)
            local diag; diag=$(_rl_diagnostics)
            echo "runner loop: STALLED in $RL_PHASE for ${RL_PHASE_AGE}s (diagnostics: ${diag:-none yet, the watchdog writes one within ${MOTHER_RUNNER_STALL_CHECK_SECS:-30}s})" ;;
        *) echo "runner loop: healthy (phase $RL_PHASE, $tick)" ;;
    esac
}
