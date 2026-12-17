#!/usr/bin/env bats
# runner_loop_stall.bats — the runner's main loop must never stall silently.
#
# Background: a single wedged step in mother-runner's `_loop` (a hung reviewer, a stuck `gh`) stops dispatch,
# promotion, adherence and everything else, and nothing said so: `mother status` looked fine and a queued job
# claimed to be "waiting on dependency ?". Contract under test:
#
#   $RUNNER_DIR/loop-phase     `<phase> <epoch> <budget_s> <poll_s> <stall_secs>`, rewritten before each step
#   $RUNNER_DIR/loop-tick.ts   epoch, written at the end of each full iteration
#   stall watchdog             separate (non-child) process; once per stall episode it logs, writes a bounded
#                              diagnostics bundle, raises runner-stalled.json + a runner_stalled needs-attention
#                              item; clears and logs `runner loop resumed` when the loop moves again. It never
#                              signals the runner and dies with it.
#   mother status / doctor     a `runner loop:` line and `.runner_loop` in JSON
#   status line                a queued job never says `dependency ?`; a stalled loop is named
#   pipeline review            MOTHER_PIPELINE_REVIEW_TIMEOUT bounds each reviewer
#
# Test-only hooks (honoured only under MOTHER_TEST_ROOT=1): MOTHER_TEST_LOOP_PHASE_TRACE=<file> and a
# $RUNNER_DIR/test-loop-block file naming a phase the loop blocks in for as long as the file exists.
#
# Safety: every process a test starts is recorded in $PIDS and killed by exact pid in teardown. Nothing is
# ever killed by pattern.

load 'test_helper'

PHASES="reap_children reap_broker worker_path_tick recover_orphans auto_resume auto_escalate promote_ready adherence_pending pipeline_job dispatch limiter holds backup archive attention progress status_lines notify sleep"

setup() {
    setup_mother_env
    export HOME="$MOTHER_ROOT/home"; mkdir -p "$HOME"
    export MOTHER_NOTIFY_TRANSPORT=none MOTHER_POSTURE_ENABLED=0
    unset MOTHER_JOB_ID MOTHER_RUNNER_STALL_WATCHDOG
    export MOTHER_BROKER_ENABLED=0 MOTHER_POLL_INTERVAL=1
    export MOTHER_RUNNER_STALL_SECS=2 MOTHER_RUNNER_STALL_CHECK_SECS=1
    export MOTHER_TEST_LOOP_PHASE_TRACE="$MOTHER_ROOT/phase-trace"
    PIDS="$MOTHER_ROOT/test-pids"; : > "$PIDS"
    RPID=""
}

teardown() {
    local p
    # The stall watchdog is not our child; take its pid from the pid file the runner wrote.
    p="$(cut -d' ' -f1 "$RUNNER_DIR/stall-watchdog.pid" 2>/dev/null)"
    [ -z "$p" ] || echo "$p" >> "$PIDS"
    [ -z "$RPID" ] || echo "$RPID" >> "$PIDS"
    while read -r p; do
        case "$p" in ''|*[!0-9]*) continue ;; esac
        kill -9 "$p" 2>/dev/null || true
    done < "$PIDS"
    teardown_mother_env
}

# ---- helpers ----

_now() { date +%s; }

_wait_until() {   # <seconds> <cmd...>
    local t="$1" i=0; shift
    while ! "$@" >/dev/null 2>&1; do
        i=$((i + 1)); [ "$i" -lt $((t * 10)) ] || return 1
        sleep 0.1
    done
}

# Start the real runner, stdout+stderr appended to runner.log like launchd does. Sets RPID (the exact pid).
_start_runner() {
    ( cd / || exit 1; exec mother-runner ) >> "$RUNNER_DIR/runner.log" 2>&1 3>&- &
    RPID=$!
    disown "$RPID" 2>/dev/null || true
    _wait_until 20 test -s "$RUNNER_DIR/runner.pid"
    _wait_until 20 test -s "$RUNNER_DIR/loop-phase"
}

# A stand-in "runner" process for the hermetic tests. Sets FAKE.
_fake_runner() {
    sleep 300 3>&- >/dev/null 2>&1 &
    FAKE=$!
    echo "$FAKE" >> "$PIDS"
    echo "$FAKE" > "$RUNNER_DIR/runner.pid"
}

# _write_loop <phase> <phase age s> <budget_s> <poll_s> <stall_secs> [tick age s]
_write_loop() {
    local now; now=$(_now)
    printf '%s %s %s %s %s\n' "$1" $((now - $2)) "$3" "$4" "$5" > "$RUNNER_DIR/loop-phase"
    echo $((now - ${6:-0})) > "$RUNNER_DIR/loop-tick.ts"
}

_cur_phase() { cut -d' ' -f1 "$RUNNER_DIR/loop-phase" 2>/dev/null; }
_cur_budget() { cut -d' ' -f3 "$RUNNER_DIR/loop-phase" 2>/dev/null; }
_in_phase() { [ "$(_cur_phase)" = "$1" ]; }
_has_stalled_file() { test -s "$RUNNER_DIR/runner-stalled.json"; }
_no_stalled_file() { ! test -e "$RUNNER_DIR/runner-stalled.json"; }
_stall_log_count() { grep -c 'runner stalled:' "$RUNNER_DIR/runner.log" 2>/dev/null || true; }
_bundle_count() { ls "$RUNNER_DIR"/stall-*.txt 2>/dev/null | grep -c . || true; }
_event_count() { grep -c "\"kind\": *\"$1\"" "$RUNNER_DIR/runner-events.jsonl" 2>/dev/null || true; }
_status_json() { mother status --format json </dev/null; }
_loop_json() { _status_json | jq -c '.runner_loop'; }
_attn_stalled() { _status_json | jq -e '[.needs_attention[] | select(.kind == "runner_stalled")] | length == 1'; }
_no_attn_stalled() { _status_json | jq -e '[.needs_attention[] | select(.kind == "runner_stalled")] | length == 0'; }
_logs_have() { grep -q "$1" "$RUNNER_DIR/runner.log"; }
_logs_count() { grep -c "$1" "$RUNNER_DIR/runner.log" 2>/dev/null || true; }

# Block the live loop in <phase> and wait for the watchdog to notice.
_block_in() {
    echo "$1" > "$RUNNER_DIR/test-loop-block"
    _wait_until 20 _in_phase "$1" || return 1
    local b; b=$(_cur_budget); b=${b:-0}
    [ "$b" -le 60 ] || b=60
    _wait_until $((b + 14)) _has_stalled_file
}

_unblock() {
    rm -f "$RUNNER_DIR/test-loop-block"
    _wait_until 20 _no_stalled_file
}

_assert_clean_bundle() {   # <file> <sentinel>
    local sz; sz=$(wc -c < "$1" | tr -d ' ')
    [ "$sz" -gt 0 ]
    [ "$sz" -le 204800 ]
    ! grep -q "$2" "$1"
}

# ===========================================================================
# The loop marker
# ===========================================================================

@test "loop marker: every top-level phase is visited once per iteration, in loop order" {
    _start_runner
    _wait_until 20 grep -qx sleep "$MOTHER_TEST_LOOP_PHASE_TRACE"
    local want got
    want=$(printf '%s\n' $PHASES)
    # First iteration only (up to the first `sleep`); sub-phases (adherence_review, pipeline_review, ...) and a
    # step that marks itself twice (backup, progress) collapse out.
    got=$(sed '/^sleep$/q' "$MOTHER_TEST_LOOP_PHASE_TRACE" | grep -Fx -f <(printf '%s\n' $PHASES) | awk '!seen[$0]++')
    [ "$got" = "$want" ] || { echo "GOT: $(echo $got)" >&3; echo "TRACE: $(tr '\n' ' ' < "$MOTHER_TEST_LOOP_PHASE_TRACE")" >&3; false; }
}

@test "loop marker: loop-phase holds <phase> <epoch> <budget_s> <poll_s> <stall_secs> [<not_ticking_s>] and loop-tick.ts advances" {
    _start_runner
    _wait_until 20 test -s "$RUNNER_DIR/loop-tick.ts"
    local line; line=$(cat "$RUNNER_DIR/loop-phase")
    [[ "$line" =~ ^[a-z_]+\ [0-9]+\ [0-9]+\ [0-9]+\ [0-9]+(\ [0-9]+)?$ ]]   # the sixth field (not_ticking_s) is optional
    set -- $line
    [ "$4" = "1" ]    # MOTHER_POLL_INTERVAL
    [ "$5" = "2" ]    # MOTHER_RUNNER_STALL_SECS
    local t1 t2; t1=$(cat "$RUNNER_DIR/loop-tick.ts")
    _wait_until 15 bash -c "[ \"\$(cat '$RUNNER_DIR/loop-tick.ts')\" != '$t1' ]"
    t2=$(cat "$RUNNER_DIR/loop-tick.ts")
    [ "$t2" -gt "$t1" ]
}

# ===========================================================================
# The stall watchdog (live runner)
# ===========================================================================

@test "watchdog: a blocked phase is reported once (log, one bundle, event, needs-attention) and resuming clears it" {
    local sentinel="SENTINEL_SECRET_$$"
    make_job leak-1 ready ".title = \"$sentinel\" | .question = \"$sentinel\""
    make_plan "$MOTHER_ROOT/leak.md"; echo "$sentinel" >> "$MOTHER_ROOT/leak.md"
    echo "{\"ts\":\"2026-11-28T00:00:00Z\",\"kind\":\"note\",\"detail\":\"$sentinel\"}" > "$EVENTS_DIR/leak-1.jsonl"

    _start_runner
    _block_in dispatch

    # Raised: log line, status JSON, needs-attention item.
    _wait_until 5 _attn_stalled
    [ "$(_loop_json | jq -r .state)" = "stalled" ]
    [ "$(jq -r .phase "$RUNNER_DIR/runner-stalled.json")" = "dispatch" ]
    [ "$(jq -r .runner_pid "$RUNNER_DIR/runner-stalled.json")" = "$RPID" ]
    local bundle; bundle=$(jq -r .bundle "$RUNNER_DIR/runner-stalled.json")
    # The marker is raised first; the bundle (lsof, a stack sample) follows within a few seconds.
    _wait_until 20 test -s "$bundle"

    # Several more check passes later it is still exactly one report.
    sleep 3
    _assert_clean_bundle "$bundle" "$sentinel"
    [ "$(_stall_log_count)" = "1" ]
    [ "$(_bundle_count)" = "1" ]
    [ "$(_event_count runner_stalled)" = "1" ]
    jq -e '.kind == "runner_stalled" and .detail.phase == "dispatch" and (.detail.stalled_s | type == "number")' \
        <(grep '"runner_stalled"' "$RUNNER_DIR/runner-events.jsonl" | head -n 1)

    # The watchdog only watches: the runner is alive and was never signalled.
    kill -0 "$RPID"
    ! _logs_have 'signal received'

    # Resume.
    _unblock
    _wait_until 5 _no_attn_stalled
    _wait_until 5 _logs_have 'runner loop resumed'
    [ "$(_event_count runner_resumed)" = "1" ]
    [ "$(_stall_log_count)" = "1" ]
}

@test "watchdog: a second stall episode is logged again with a new bundle" {
    _start_runner
    _block_in dispatch
    _unblock
    sleep 1
    _block_in dispatch
    _wait_until 5 bash -c "[ \"\$(grep -c 'runner stalled:' '$RUNNER_DIR/runner.log')\" = 2 ]"
    _wait_until 20 bash -c "[ \"\$(ls '$RUNNER_DIR'/stall-*.txt | grep -c .)\" = 2 ]"
    [ "$(_stall_log_count)" = "2" ]
    [ "$(_bundle_count)" = "2" ]
    [ "$(_event_count runner_stalled)" = "2" ]
    [ "$(_event_count runner_resumed)" = "1" ]
    ! _logs_have 'signal received'
    kill -0 "$RPID"
}

@test "watchdog: is its own process (not a child of the runner), exactly one, and the runner stays alive" {
    _start_runner
    _wait_until 15 test -s "$RUNNER_DIR/stall-watchdog.pid"
    [ "$(grep -c . "$RUNNER_DIR/stall-watchdog.pid")" = "1" ]
    local wd; wd=$(cut -d' ' -f1 "$RUNNER_DIR/stall-watchdog.pid")
    [[ "$wd" =~ ^[0-9]+$ ]]
    kill -0 "$wd"
    [ "$wd" != "$RPID" ]
    local pp; pp=$(ps -o ppid= -p "$wd" | tr -d ' ')
    [ "$pp" != "$RPID" ]
    [ "$pp" != "$(cat "$RUNNER_DIR/runner.pid")" ]
}

@test "watchdog: exits on its own when the runner is SIGKILLed" {
    _start_runner
    _wait_until 15 test -s "$RUNNER_DIR/stall-watchdog.pid"
    local wd; wd=$(cut -d' ' -f1 "$RUNNER_DIR/stall-watchdog.pid")
    kill -0 "$wd"
    kill -9 "$RPID"   # exact pid started by this test
    _wait_until 10 bash -c "! kill -0 $wd 2>/dev/null"
    ! kill -0 "$wd" 2>/dev/null
}

@test "watchdog: a graceful runner shutdown (TERM) stops it" {
    _start_runner
    _wait_until 15 test -s "$RUNNER_DIR/stall-watchdog.pid"
    local wd; wd=$(cut -d' ' -f1 "$RUNNER_DIR/stall-watchdog.pid")
    kill -TERM "$RPID"
    _wait_until 20 bash -c "! kill -0 $RPID 2>/dev/null"
    _wait_until 10 bash -c "! kill -0 $wd 2>/dev/null"
    ! kill -0 "$wd" 2>/dev/null
}

@test "watchdog: MOTHER_RUNNER_STALL_WATCHDOG=0 starts no watchdog" {
    export MOTHER_RUNNER_STALL_WATCHDOG=0
    _start_runner
    sleep 2
    [ ! -s "$RUNNER_DIR/stall-watchdog.pid" ]
}

# ===========================================================================
# The watchdog check pass (hermetic: no loop running)
# ===========================================================================

@test "stall-check: two consecutive stalled passes report once, bounded and without job content; a fresh phase resumes" {
    local sentinel="SENTINEL_SECRET_$$"
    make_job leak-2 running ".title = \"$sentinel\" | .question = \"$sentinel\""
    make_plan "$MOTHER_ROOT/leak2.md"; echo "$sentinel" >> "$MOTHER_ROOT/leak2.md"
    echo "{\"ts\":\"2026-11-28T00:00:00Z\",\"kind\":\"note\",\"detail\":\"$sentinel\"}" > "$EVENTS_DIR/leak-2.jsonl"
    _fake_runner
    _write_loop dispatch 1000 0 1 2

    # One stalled read is not yet an alarm.
    run bash -c "mother-runner --stall-check $FAKE >> '$RUNNER_DIR/runner.log' 2>&1"
    [ "$status" -eq 0 ]
    [ "$(_stall_log_count)" = "0" ]
    [ ! -e "$RUNNER_DIR/runner-stalled.json" ]

    # The second consecutive stalled read of the same episode is.
    run bash -c "mother-runner --stall-check $FAKE >> '$RUNNER_DIR/runner.log' 2>&1"
    [ "$status" -eq 0 ]
    [ "$(_stall_log_count)" = "1" ]
    grep -q 'runner stalled: phase=dispatch for ' "$RUNNER_DIR/runner.log"
    jq -e '.phase == "dispatch" and (.stalled_s >= 1000) and (.runner_pid == '"$FAKE"')' "$RUNNER_DIR/runner-stalled.json"
    local bundle; bundle=$(jq -r .bundle "$RUNNER_DIR/runner-stalled.json")
    _wait_until 20 test -s "$bundle"
    _assert_clean_bundle "$bundle" "$sentinel"
    [ "$(_event_count runner_stalled)" = "1" ]

    # Same episode, third pass: nothing new.
    mother-runner --stall-check "$FAKE" >> "$RUNNER_DIR/runner.log" 2>&1
    [ "$(_stall_log_count)" = "1" ]
    [ "$(_bundle_count)" = "1" ]
    [ "$(_event_count runner_stalled)" = "1" ]

    # The loop moves again.
    _write_loop notify 0 0 1 2
    mother-runner --stall-check "$FAKE" >> "$RUNNER_DIR/runner.log" 2>&1
    [ ! -e "$RUNNER_DIR/runner-stalled.json" ]
    _logs_have 'runner loop resumed'
    [ "$(_event_count runner_resumed)" = "1" ]

    # A later stall is a new episode (two stalled reads again).
    _write_loop dispatch 1000 0 1 2
    mother-runner --stall-check "$FAKE" >> "$RUNNER_DIR/runner.log" 2>&1
    [ "$(_stall_log_count)" = "1" ]
    mother-runner --stall-check "$FAKE" >> "$RUNNER_DIR/runner.log" 2>&1
    [ "$(_stall_log_count)" = "2" ]
    [ "$(_event_count runner_stalled)" = "2" ]
}

@test "stall-check: a phase within its budget plus the stall threshold is not a stall" {
    _fake_runner
    _write_loop adherence_review 100 600 1 2   # 100s into a 600s-budget step
    mother-runner --stall-check "$FAKE" >> "$RUNNER_DIR/runner.log" 2>&1
    [ "$(_stall_log_count)" = "0" ]
    [ ! -e "$RUNNER_DIR/runner-stalled.json" ]
}

# ===========================================================================
# mother status / doctor
# ===========================================================================

@test "status: a ticking loop is reported healthy, in text and JSON" {
    _fake_runner
    _write_loop dispatch 0 0 2 180 1
    run mother status </dev/null
    [[ "$output" == *"runner loop: healthy (phase dispatch, last tick "*"s ago)"* ]]
    run _loop_json
    jq -e --argjson p "$FAKE" '.state == "healthy" and .phase == "dispatch" and .stall_secs == 180 and .runner_pid == $p
        and (.phase_age_s | type == "number") and (.last_tick_age_s | type == "number") and .phase_budget_s == 0' <<< "$output"
}

@test "status: a phase older than stall_secs plus its budget is reported STALLED with the diagnostics file" {
    _fake_runner
    _write_loop dispatch 1000 0 2 180 1000
    echo "bundle" > "$RUNNER_DIR/stall-1.txt"
    # The watchdog's marker names the stuck step by its start epoch (loop-phase field 2).
    local ps; ps=$(cut -d' ' -f2 "$RUNNER_DIR/loop-phase")
    jq -nc --argjson p "$FAKE" --arg b "$RUNNER_DIR/stall-1.txt" --argjson ps "$ps" \
        '{since: 1, phase: "dispatch", phase_since: $ps, stalled_s: 1000, bundle: $b, runner_pid: $p}' > "$RUNNER_DIR/runner-stalled.json"
    run mother status </dev/null
    [[ "$output" == *"runner loop: STALLED in dispatch for "*"s (diagnostics: $RUNNER_DIR/stall-1.txt)"* ]]
    run _loop_json
    jq -e '.state == "stalled" and .phase == "dispatch" and (.phase_age_s >= 1000) and (.diagnostics | endswith("stall-1.txt"))' <<< "$output"
    _attn_stalled
    run bash -c "mother status --format json </dev/null | jq -r '.needs_attention[] | select(.kind==\"runner_stalled\") | .job_id'"
    [ "$output" = "" ]
}

@test "status: a marker left by an earlier stall episode is not shown as this stall's diagnostics" {
    _fake_runner
    _write_loop dispatch 1000 0 2 180 1000
    echo "bundle" > "$RUNNER_DIR/stall-1.txt"
    jq -nc --argjson p "$FAKE" --arg b "$RUNNER_DIR/stall-1.txt" \
        '{since: 1, phase: "notify", phase_since: 1, stalled_s: 1000, bundle: $b, runner_pid: $p}' > "$RUNNER_DIR/runner-stalled.json"
    run mother status </dev/null
    [[ "$output" == *"runner loop: STALLED in dispatch"* ]]
    [[ "$output" != *"diagnostics: $RUNNER_DIR/stall-1.txt"* ]]
    run _loop_json
    jq -e '.diagnostics == null' <<< "$output"
}

@test "status: a long phase inside its own budget is still healthy" {
    _fake_runner
    _write_loop adherence_review 500 2400 2 180 1
    run _loop_json
    [ "$(jq -r .state <<< "$output")" = "healthy" ]
    [ "$(jq -r .phase_budget_s <<< "$output")" = "2400" ]
}

@test "status: no runner pid, or a dead one, is 'not running'" {
    run mother status </dev/null
    [[ "$output" == *"runner loop: not running"* ]]
    [ "$(_loop_json | jq -r .state)" = "not_running" ]

    sleep 300 3>&- >/dev/null 2>&1 &
    local p=$!
    echo "$p" > "$RUNNER_DIR/runner.pid"
    _write_loop dispatch 1000 0 2 180
    kill "$p"; wait "$p" 2>/dev/null || true
    [ "$(_loop_json | jq -r .state)" = "not_running" ]
}

@test "status: a live runner pid with no loop-phase file is 'unknown', not healthy" {
    _fake_runner
    [ "$(_loop_json | jq -r .state)" = "unknown" ]
}

@test "doctor: prints a 'runner loop:' line" {
    _fake_runner
    _write_loop dispatch 0 0 2 180 1
    run mother doctor </dev/null
    [[ "$output" == *"runner loop:"* ]]
}

# ===========================================================================
# Status line labels
# ===========================================================================

_sj() {   # <job id>  — status object from a direct library call
    bash -c "set -u; source '$_LIB_DIR/state.sh'; source '$_LIB_DIR/runner_loop.sh'; source '$_LIB_DIR/status_line.sh'; mother_job_status_json \"\$1\"" _ "$JOBS_DIR/$1.json"
}
_text() { _sj "$1" | jq -r '.text'; }
_reason() { _sj "$1" | jq -r '.reason'; }

@test "status line: a queued job with no dependencies never says 'dependency ?'" {
    make_job q-1 queued
    [ "$(_text q-1)" = "waiting: queued; the runner promotes it on its next tick" ]
    [ "$(_reason q-1)" = "next" ]
    make_job q-2 queued '.depends_on = null'
    [[ "$(_text q-2)" != *"dependency"* ]]
    make_job q-3 queued 'del(.depends_on)'
    [[ "$(_text q-3)" != *"dependency"* ]]
    # Same on a healthy ticking loop.
    _fake_runner; _write_loop dispatch 0 0 2 180 1
    [ "$(_text q-1)" = "waiting: queued; the runner promotes it on its next tick" ]
}

@test "status line: a queued job with a dependency and no dep_wait record names the dependency" {
    make_job q-4 queued '.depends_on = ["X"]'
    [[ "$(_text q-4)" == *"held: dependency X: waiting on dependencies"* ]]
    [ "$(_reason q-4)" = "dependency_wait" ]
}

@test "status line: when the loop is stalled every queued or ready job without a supervisor says the runner is not ticking" {
    _fake_runner
    _write_loop dispatch 1000 0 2 180 1000
    make_job s-q queued
    make_job s-r ready
    make_job s-d queued '.depends_on = ["X"]'
    for j in s-q s-r s-d; do
        [ "$(_text $j)" = "waiting: the runner loop is not ticking (see mother status)" ]
        [ "$(_reason $j)" = "runner_stalled" ]
    done
}

@test "status line: a stale loop-tick.ts with a phase past budget + the not-ticking slack also says the runner is not ticking" {
    _fake_runner
    _write_loop dispatch 100 0 2 180 100   # under stall_secs, but ticks stopped long ago (slack is 60 s)
    make_job s-q2 queued
    [ "$(_reason s-q2)" = "runner_stalled" ]
}

@test "status line: texts are unchanged while the loop is healthy" {
    _fake_runner
    _write_loop dispatch 0 0 2 180 1
    make_job h-r ready
    [ "$(_reason h-r)" != "runner_stalled" ]
    # A long step inside its budget is not a stall either.
    _write_loop adherence_review 100 2400 2 180 100
    [ "$(_reason h-r)" != "runner_stalled" ]
}

@test "status line: the STATUS column of mother list and .status_line in JSON carry the stalled label" {
    _fake_runner
    _write_loop dispatch 1000 0 2 180 1000
    make_job l-1 queued
    run mother list --format json </dev/null
    [ "$(jq -r '.[] | select(.id=="l-1") | .status_line' <<< "$output")" = "waiting: the runner loop is not ticking (see mother status)" ]
    run mother list </dev/null
    [[ "$output" == *"the runner loop is not ticking"* ]]
}

@test "limiter: a queued job with no dependencies waits for 'promote_wait', and the reason does not blame dependencies" {
    unset MOTHER_LIMITER_MODE
    mkdir -p "$MOTHER_ROOT/limiter"
    printf '%s' "{\"posture\":\"Cruise\",\"stale_input\":false,\"five_hour\":{\"used_pct\":0,\"resets_at\":$(( $(_now) + 3600 ))},\"seven_day\":{\"used_pct\":0,\"resets_at\":$(( $(_now) + 86400 ))}}" > "$MOTHER_BISHOP_POSTURE_FILE"
    make_job lq-1 queued
    run mother-limiter tick --root "$MOTHER_ROOT"
    [ "$status" -eq 0 ]
    run jq -r '.waiting[] | select(.id == "lq-1") | .code' "$MOTHER_ROOT/limiter/state.json"
    [ "$output" = "promote_wait" ]
    run jq -r '.waiting[] | select(.id == "lq-1") | .reason' "$MOTHER_ROOT/limiter/state.json"
    [[ "$output" != *[Dd]ependenc* ]]
    [ -n "$output" ]

    # A job that really waits on a dependency keeps saying so.
    make_job lq-2 queued '.depends_on = ["lq-9"] | .dep_wait = {dep_id: "lq-9", status: "wait", reason: "dependency lq-9 is still running"}'
    mother-limiter tick --root "$MOTHER_ROOT" >/dev/null
    run jq -r '.waiting[] | select(.id == "lq-2") | .code' "$MOTHER_ROOT/limiter/state.json"
    [ "$output" = "dep_wait" ]
}

# ===========================================================================
# status-lines.json stays honest during a stall
# ===========================================================================

NT_TEXT="waiting: the runner loop is not ticking (see mother status)"
Q_TEXT="waiting: queued; the runner promotes it on its next tick"

_sl_text() { jq -r --arg id "$1" '.jobs[$id].text // "absent"' "$RUNNER_DIR/status-lines.json" 2>/dev/null; }
_sl_reason() { jq -r --arg id "$1" '.jobs[$id].reason // "absent"' "$RUNNER_DIR/status-lines.json" 2>/dev/null; }
_sl_is() { [ "$(_sl_text "$1")" = "$2" ]; }
_sl_is_not() { [ "$(_sl_text "$1")" != "absent" ] && [ "$(_sl_text "$1")" != "$2" ]; }

@test "stall-check: while a stall is alarmed every pass keeps status-lines.json saying the loop is not ticking, and recovery restores normal lines" {
    _fake_runner
    _write_loop dispatch 1000 0 1 2 1000
    make_job q-a queued

    mother-runner --stall-check "$FAKE" >> "$RUNNER_DIR/runner.log" 2>&1
    mother-runner --stall-check "$FAKE" >> "$RUNNER_DIR/runner.log" 2>&1
    [ "$(_sl_text q-a)" = "$NT_TEXT" ]
    [ "$(_sl_reason q-a)" = "runner_stalled" ]

    # A job created after the stall began is covered by the next pass.
    make_job q-b queued
    mother-runner --stall-check "$FAKE" >> "$RUNNER_DIR/runner.log" 2>&1
    [ "$(_sl_text q-b)" = "$NT_TEXT" ]
    [ "$(_sl_text q-a)" = "$NT_TEXT" ]

    # Recovery rewrites normal lines.
    _write_loop notify 0 0 1 2 0
    mother-runner --stall-check "$FAKE" >> "$RUNNER_DIR/runner.log" 2>&1
    [ "$(_sl_text q-a)" = "$Q_TEXT" ]
    [ "$(_sl_text q-b)" = "$Q_TEXT" ]
    [ "$(_sl_reason q-a)" = "next" ]

    # The watchdog never signalled the stand-in runner.
    kill -0 "$FAKE"
}

@test "watchdog: a live blocked runner gets status-lines.json updated for old and new jobs, and normal lines after it resumes" {
    make_job live-a queued '.depends_on = ["X"]'
    _start_runner
    _block_in dispatch
    _wait_until 30 _sl_is live-a "$NT_TEXT"

    make_job live-b queued '.depends_on = ["X"]'
    _wait_until 30 _sl_is live-b "$NT_TEXT"

    _unblock
    _wait_until 30 _sl_is_not live-a "$NT_TEXT"
    _wait_until 30 _sl_is_not live-b "$NT_TEXT"
    kill -0 "$RPID"
    ! _logs_have 'signal received'
}

# ===========================================================================
# One "not ticking" predicate (slack = max(3 * poll, 60))
# ===========================================================================

@test "not ticking: a 20 s unbudgeted step is healthy everywhere" {
    _fake_runner
    _write_loop limiter 20 0 2 180 20
    make_job nt-1 queued
    [ "$(_reason nt-1)" != "runner_stalled" ]
    run mother status </dev/null
    [[ "$output" == *"runner loop: healthy"* ]]
    run _loop_json
    jq -e '.not_ticking == false and .not_ticking_secs == 60' <<< "$output"
}

@test "not ticking: a 90 s unbudgeted step with a stale tick is not ticking, but not stalled" {
    _fake_runner
    _write_loop limiter 90 0 2 180 90
    make_job nt-2 queued
    [ "$(_reason nt-2)" = "runner_stalled" ]
    [ "$(_text nt-2)" = "$NT_TEXT" ]
    run _loop_json
    jq -e '.not_ticking == true and .state != "stalled"' <<< "$output"
    run mother status </dev/null
    [[ "$output" == *"runner loop: not ticking"* ]]
    [[ "$output" != *"runner loop: STALLED"* ]]
}

@test "not ticking: mother list and mother status agree across phase/tick/budget combinations" {
    _fake_runner
    make_job ag-1 queued
    local tuple pa ta bud nt label
    # No tuple sits within a few seconds below a boundary: each surface reads the clock separately.
    for tuple in "0 0 0" "20 20 0" "45 45 0" "61 61 0" "90 90 0" "90 10 0" "10 90 0" "100 100 100" "170 100 100" "200 200 100" "500 5 2400" "1000 1000 0"; do
        set -- $tuple; pa=$1; ta=$2; bud=$3
        _write_loop dispatch "$pa" "$bud" 2 180 "$ta"
        nt=$(_loop_json | jq -r .not_ticking)
        label=$(mother list --format json </dev/null | jq -r '.[] | select(.id=="ag-1") | .status_line')
        if [ "$nt" = "true" ]; then
            [ "$label" = "$NT_TEXT" ] || { echo "tuple '$tuple': not_ticking true but label '$label'" >&3; false; }
        else
            [ "$label" != "$NT_TEXT" ] || { echo "tuple '$tuple': not_ticking false but label is the not-ticking text" >&3; false; }
        fi
    done
}

@test "not ticking: MOTHER_RUNNER_NOT_TICKING_SECS lowers the slack in both surfaces" {
    _fake_runner
    export MOTHER_RUNNER_NOT_TICKING_SECS=10
    _write_loop limiter 20 0 2 180 20
    make_job nt-3 queued
    [ "$(_text nt-3)" = "$NT_TEXT" ]
    run _loop_json
    jq -e '.not_ticking == true and .not_ticking_secs == 10' <<< "$output"
    run mother status </dev/null
    [[ "$output" == *"runner loop: not ticking"* ]]
}

@test "not ticking: a sixth loop-phase field overrides the slack" {
    _fake_runner
    local now; now=$(_now)
    printf 'limiter %s 0 2 180 15\n' $((now - 20)) > "$RUNNER_DIR/loop-phase"
    echo $((now - 20)) > "$RUNNER_DIR/loop-tick.ts"
    run _loop_json
    jq -e '.not_ticking == true and .not_ticking_secs == 15' <<< "$output"
}

# ===========================================================================
# Sleep/wake guard and two-read alarm (injected clock)
# ===========================================================================

T0=2000000000

_loop_at() {   # <phase> <phase epoch> [tick epoch]
    printf '%s %s 0 1 180\n' "$1" "$2" > "$RUNNER_DIR/loop-phase"
    echo "${3:-$2}" > "$RUNNER_DIR/loop-tick.ts"
}
_pass_at() {   # <epoch>
    MOTHER_TEST_NOW="$1" mother-runner --stall-check "$FAKE" >> "$RUNNER_DIR/runner.log" 2>&1
}
_wd_setup() {
    export MOTHER_RUNNER_STALL_CHECK_SECS=30 MOTHER_RUNNER_STALL_SECS=180
    _fake_runner
}

@test "watchdog wake guard: a pass after a long gap is skipped, and a recovered loop is never alarmed" {
    _wd_setup
    _loop_at dispatch $((T0 - 1)) "$T0"
    _pass_at "$T0"
    [ "$(_stall_log_count)" = "0" ]

    # Laptop slept: the phase looks 3605 s old, but the gap since the last pass is 3600 s.
    _loop_at dispatch $((T0 - 5)) "$T0"
    _pass_at $((T0 + 3600))
    _logs_have 'watchdog: skipped a pass'
    [ "$(_stall_log_count)" = "0" ]
    _no_stalled_file
    [ "$(_bundle_count)" = "0" ]

    # The loop moved on after waking.
    _loop_at dispatch $((T0 + 3610))
    _pass_at $((T0 + 3630))
    [ "$(_stall_log_count)" = "0" ]
    _no_stalled_file
    [ "$(_bundle_count)" = "0" ]
}

@test "watchdog wake guard: a genuinely stuck step is alarmed on the second stalled read after the skipped pass" {
    _wd_setup
    _loop_at dispatch $((T0 - 1)) "$T0"
    _pass_at "$T0"

    _loop_at dispatch $((T0 - 5)) "$T0"
    _pass_at $((T0 + 3600))
    _logs_have 'watchdog: skipped a pass'
    _no_stalled_file

    _pass_at $((T0 + 3630))
    [ "$(_stall_log_count)" = "0" ]
    _no_stalled_file

    _pass_at $((T0 + 3660))
    [ "$(_stall_log_count)" = "1" ]
    _has_stalled_file
}

@test "watchdog: a stalled read followed by a healthy read is not an alarm" {
    _wd_setup
    _loop_at dispatch $((T0 - 1000)) "$T0"
    _pass_at "$T0"
    _loop_at dispatch $((T0 + 25)) "$T0"
    _pass_at $((T0 + 30))
    [ "$(_stall_log_count)" = "0" ]
    _no_stalled_file
    # A stalled read after the healthy one starts the count again.
    _loop_at dispatch $((T0 - 1000)) "$T0"
    _pass_at $((T0 + 60))
    [ "$(_stall_log_count)" = "0" ]
    _no_stalled_file
}

@test "watchdog: a change of stalled phase between reads resets the two-read count" {
    _wd_setup
    _loop_at dispatch $((T0 - 1000)) "$T0"
    _pass_at "$T0"
    _loop_at limiter $((T0 - 900)) "$T0"
    _pass_at $((T0 + 30))
    [ "$(_stall_log_count)" = "0" ]
    _no_stalled_file
    _pass_at $((T0 + 60))
    [ "$(_stall_log_count)" = "1" ]
    _has_stalled_file
}

# ===========================================================================
# Bundle pruning, watchdog liveness, last stall
# ===========================================================================

@test "watchdog: at most 10 stall bundles are kept, the newest by epoch" {
    _fake_runner
    local i
    for i in $(seq 1 12); do
        printf 'old bundle\n' > "$RUNNER_DIR/stall-$(printf '10000000%02d' "$i").txt"
    done
    _write_loop dispatch 1000 0 1 2
    mother-runner --stall-check "$FAKE" >> "$RUNNER_DIR/runner.log" 2>&1
    mother-runner --stall-check "$FAKE" >> "$RUNNER_DIR/runner.log" 2>&1
    local bundle; bundle=$(jq -r .bundle "$RUNNER_DIR/runner-stalled.json")
    _wait_until 20 test -s "$bundle"
    _wait_until 20 bash -c "[ \"\$(ls '$RUNNER_DIR'/stall-*.txt | grep -c .)\" -le 10 ]"
    [ "$(_bundle_count)" -le 10 ]
    [ -s "$bundle" ]
    [ -e "$RUNNER_DIR/stall-1000000012.txt" ]
    [ -e "$RUNNER_DIR/stall-1000000011.txt" ]
    [ ! -e "$RUNNER_DIR/stall-1000000001.txt" ]
    [ ! -e "$RUNNER_DIR/stall-1000000002.txt" ]
    [ ! -e "$RUNNER_DIR/stall-1000000003.txt" ]
}

@test "doctor and status: the stall watchdog is reported not running when there is no live watchdog" {
    _fake_runner
    _write_loop dispatch 0 0 2 180 1
    run mother doctor </dev/null
    [[ "$output" == *"stall watchdog: not running"* ]]
    [ "$(_loop_json | jq -r .watchdog)" = "not_running" ]
}

@test "doctor and status: a live process named by stall-watchdog.pid with its start time is reported alive" {
    _fake_runner
    _write_loop dispatch 0 0 2 180 1
    sleep 300 3>&- >/dev/null 2>&1 &
    local p=$!
    echo "$p" >> "$PIDS"
    local ls; ls=$(ps -o lstart= -p "$p" | tr -s ' ' | sed 's/^ *//;s/ *$//')
    echo "$p $ls" > "$RUNNER_DIR/stall-watchdog.pid"
    run mother doctor </dev/null
    [[ "$output" == *"stall watchdog: alive"* ]]
    [ "$(_loop_json | jq -r .watchdog)" = "alive" ]

    # The same pid with a different start time (a reused pid) is not the watchdog.
    echo "$p Thu Jan  1 00:00:00 1970" > "$RUNNER_DIR/stall-watchdog.pid"
    [ "$(_loop_json | jq -r .watchdog)" = "not_running" ]
}

@test "doctor and status: a live runner's own watchdog is reported alive" {
    _start_runner
    _wait_until 15 test -s "$RUNNER_DIR/stall-watchdog.pid"
    [ "$(_loop_json | jq -r .watchdog)" = "alive" ]
    run mother doctor </dev/null
    [[ "$output" == *"stall watchdog: alive"* ]]
}

@test "status: last_stall is null with no stall, and names the newest stall after one" {
    _fake_runner
    _write_loop dispatch 1000 0 1 2 1000
    [ "$(_loop_json | jq -c .last_stall)" = "null" ]
    run mother status </dev/null
    [[ "$output" != *"last stall:"* ]]

    mother-runner --stall-check "$FAKE" >> "$RUNNER_DIR/runner.log" 2>&1
    mother-runner --stall-check "$FAKE" >> "$RUNNER_DIR/runner.log" 2>&1
    [ "$(_stall_log_count)" = "1" ]
    run _loop_json
    jq -e '.last_stall.phase == "dispatch" and (.last_stall.stalled_s >= 1000) and (.last_stall.ts != null) and (.last_stall.bundle | type == "string")' <<< "$output"
    run mother status </dev/null
    [[ "$output" == *"last stall:"* ]]
}

# ===========================================================================
# Reviewer bound derived from the review-phase caps
# ===========================================================================

_cfg() { mother-runner --publish-config-tick >/dev/null 2>&1; jq -r ".$1" "$RUNNER_DIR/effective-config.json"; }

@test "config: the pipeline reviewer bound defaults to a value derived from the review-phase caps" {
    unset MOTHER_PIPELINE_REVIEW_TIMEOUT MOTHER_BACKOFF_MAX_S MOTHER_REVIEW_RATELIMIT_RETRIES MOTHER_PIPELINE_REVIEW_RUN_S
    [ "$(_cfg pipeline_review_timeout_s)" = "7500" ]
    [ "$(_cfg pipeline_review_timeout_source)" = "derived" ]
}

@test "config: the derived reviewer bound follows the backoff and retry caps" {
    unset MOTHER_PIPELINE_REVIEW_TIMEOUT MOTHER_PIPELINE_REVIEW_RUN_S
    export MOTHER_BACKOFF_MAX_S=100 MOTHER_REVIEW_RATELIMIT_RETRIES=0
    [ "$(_cfg pipeline_review_timeout_s)" = "1900" ]
    [ "$(_cfg pipeline_review_timeout_source)" = "derived" ]
}

@test "config: MOTHER_PIPELINE_REVIEW_TIMEOUT wins and is reported as env" {
    unset MOTHER_BACKOFF_MAX_S MOTHER_REVIEW_RATELIMIT_RETRIES MOTHER_PIPELINE_REVIEW_RUN_S
    export MOTHER_PIPELINE_REVIEW_TIMEOUT=50
    [ "$(_cfg pipeline_review_timeout_s)" = "50" ]
    [ "$(_cfg pipeline_review_timeout_source)" = "env" ]
}

# ===========================================================================
# Pipeline reviewer bound
# ===========================================================================

_pipeline_setup() {
    mkdir -p "$RUNNER_DIR/children"
    export TEST_REPO_DIR="$MOTHER_ROOT/testrepo"
    git init -q "$TEST_REPO_DIR"
    git -C "$TEST_REPO_DIR" config user.email "test@test.com"
    git -C "$TEST_REPO_DIR" config user.name "Test"
    touch "$TEST_REPO_DIR/README.md"
    git -C "$TEST_REPO_DIR" add -A
    git -C "$TEST_REPO_DIR" commit -q -m init
    printf '#!/usr/bin/env bash\nexit 0\n' > "$_MOCK_BIN/gh"; chmod +x "$_MOCK_BIN/gh"
    export MOTHER_PIPELINE_ENABLED=1 MOTHER_PIPELINE_CYCLE_CAP=3
    # A reviewer that never exits: records its pid (so teardown can kill exactly it), then sleeps.
    HANG_PID="$MOTHER_ROOT/hang.pid"
    printf '#!/usr/bin/env bash\necho $$ > "%s"\nexec sleep 60\n' "$HANG_PID" > "$_MOCK_BIN/claude"
    chmod +x "$_MOCK_BIN/claude"
    ( while [ ! -s "$HANG_PID" ]; do sleep 0.2; done; cat "$HANG_PID" >> "$PIDS" ) >/dev/null 2>&1 3>&- &
    echo $! >> "$PIDS"
}

@test "pipeline review: a sole reviewer that never exits is cut at MOTHER_PIPELINE_REVIEW_TIMEOUT and the job is held, not shipped" {
    _pipeline_setup
    make_pipeline_job hang-1 marty \
        '.repo_path = "'"$TEST_REPO_DIR"'" | .pipeline.reviewers = ["perri"] | .pipeline.review_cycle = 0 | .pipeline.cycle_cap = 3'
    jq '.pipeline.phase = "review" | .state = "succeeded"' "$JOBS_DIR/hang-1.json" > "$JOBS_DIR/hang-1.json.new"
    mv "$JOBS_DIR/hang-1.json.new" "$JOBS_DIR/hang-1.json"

    local s e
    s=$(_now)
    MOTHER_PIPELINE_REVIEW_TIMEOUT=2 run mother-runner --driver-tick
    e=$(_now)
    [ "$status" -eq 0 ]
    [ $((e - s)) -lt 25 ]    # the stub sleeps 60s
    [[ "$output" == *"pipeline: hang-1: reviewer perri timed out after 2s (treated as no findings)"* ]]

    # Nothing reviewed the change, so it must not ship.
    [ "$(jq -r .pipeline.phase "$JOBS_DIR/hang-1.json")" = "blocked" ]
    [ "$(jq -r .state "$JOBS_DIR/hang-1.json")" = "awaiting" ]
}

@test "pipeline review: a reviewer that finishes inside the bound is not reported as timed out" {
    _pipeline_setup
    printf '#!/usr/bin/env bash\nprintf "Review.\\n\\n```findings\\n[]\\n```\\n"\nexit 0\n' > "$_MOCK_BIN/claude"
    make_pipeline_job fast-1 marty \
        '.repo_path = "'"$TEST_REPO_DIR"'" | .pipeline.reviewers = ["perri"] | .pipeline.review_cycle = 0 | .pipeline.cycle_cap = 3'
    jq '.pipeline.phase = "review" | .state = "succeeded"' "$JOBS_DIR/fast-1.json" > "$JOBS_DIR/fast-1.json.new"
    mv "$JOBS_DIR/fast-1.json.new" "$JOBS_DIR/fast-1.json"
    MOTHER_PIPELINE_REVIEW_TIMEOUT=30 run mother-runner --driver-tick
    [ "$status" -eq 0 ]
    [[ "$output" != *"timed out"* ]]
    [ "$(jq -r .pipeline.phase "$JOBS_DIR/fast-1.json")" = "done" ]
    [ "$(jq -r .state "$JOBS_DIR/fast-1.json")" = "succeeded" ]
}

# A claude stub: agents named in HANG_AGENTS hang (their pid is recorded in $PIDS for exact teardown); the rest
# print a valid, empty findings block.
_selective_stub() {
    export PIDS
    cat > "$_MOCK_BIN/claude" <<'STUB'
#!/usr/bin/env bash
agent=""
while [ $# -gt 0 ]; do
    if [ "$1" = "--agent" ]; then agent="${2:-}"; fi
    shift
done
case " ${HANG_AGENTS:-} " in
    *" $agent "*) echo $$ >> "$PIDS"; exec sleep 60 ;;
esac
printf 'Review.\n\n```findings\n[]\n```\n'
exit 0
STUB
    chmod +x "$_MOCK_BIN/claude"
}

_review_job() {   # <id> <reviewers json>
    make_pipeline_job "$1" marty \
        '.repo_path = "'"$TEST_REPO_DIR"'" | .pipeline.reviewers = '"$2"' | .pipeline.review_cycle = 0 | .pipeline.cycle_cap = 3'
    jq '.pipeline.phase = "review" | .state = "succeeded"' "$JOBS_DIR/$1.json" > "$JOBS_DIR/$1.json.new"
    mv "$JOBS_DIR/$1.json.new" "$JOBS_DIR/$1.json"
}

@test "pipeline review: when every reviewer times out the job is held as review_incomplete" {
    _pipeline_setup
    _selective_stub
    export HANG_AGENTS="perri archie"
    _review_job all-hang '["perri","archie"]'

    local s e
    s=$(_now)
    MOTHER_PIPELINE_REVIEW_TIMEOUT=2 run mother-runner --driver-tick
    e=$(_now)
    [ "$status" -eq 0 ]
    [ $((e - s)) -lt 25 ]

    local f="$JOBS_DIR/all-hang.json"
    [ "$(jq -r .state "$f")" = "awaiting" ]
    [ "$(jq -r .activity "$f")" = "pipeline_blocked" ]
    [ "$(jq -r .pipeline.phase "$f")" = "blocked" ]
    [ "$(jq -r .needs_attention.reason "$f")" = "review_incomplete" ]
    [ "$(jq -r .needs_attention.note "$f")" = "no reviewer produced a review" ]
    jq -e 'select(.kind == "pipeline_blocked" and .detail.reason == "review_incomplete")' "$EVENTS_DIR/all-hang.jsonl"
    run bash -c "mother status --format json </dev/null | jq -e '[.needs_attention[] | select(.job_id == \"all-hang\" and .reason == \"review_incomplete\")] | length == 1'"
    [ "$status" -eq 0 ]
}

@test "pipeline review: one of three reviewers timing out does not hold the job; it ships" {
    _pipeline_setup
    _selective_stub
    export HANG_AGENTS="archie"
    _review_job one-hang '["perri","archie","cody"]'

    MOTHER_PIPELINE_REVIEW_TIMEOUT=10 run mother-runner --driver-tick
    [ "$status" -eq 0 ]
    [[ "$output" == *"reviewer archie timed out after 10s"* ]]

    local f="$JOBS_DIR/one-hang.json"
    [ "$(jq -r .pipeline.phase "$f")" = "done" ]
    [ "$(jq -r .state "$f")" = "succeeded" ]
    [ "$(jq -r '.needs_attention // "none"' "$f")" = "none" ]
}

@test "pipeline review: every reviewer returning empty-but-valid findings ships" {
    _pipeline_setup
    _selective_stub
    export HANG_AGENTS=""
    _review_job all-ok '["perri","archie"]'

    MOTHER_PIPELINE_REVIEW_TIMEOUT=30 run mother-runner --driver-tick
    [ "$status" -eq 0 ]
    [ "$(jq -r .pipeline.phase "$JOBS_DIR/all-ok.json")" = "done" ]
    [ "$(jq -r .state "$JOBS_DIR/all-ok.json")" = "succeeded" ]
}
