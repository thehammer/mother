#!/usr/bin/env bats
# archive_watchdog.bats — tests for _maybe_archive's detached sweep.
#
# History: the hourly archive sweep used to run inline in the single-threaded
# `_loop`. On 2026-08-12 a wedged sweep blocked dispatch for ~4 hours, so a
# MOTHER_ARCHIVE_TIMEOUT watchdog was added. On 2026-11-29 a slow sweep (445
# pending teardowns, Docker down) hit that 300 s watchdog twice in a row and
# still delayed dispatch each time. The sweep now runs DETACHED: `_maybe_archive`
# forks it, records its pid in $RUNNER_DIR/archive-sweep.pid and returns at once;
# the watchdog lives inside the detached subshell.

load 'test_helper'

setup() {
    setup_mother_env
    _FAKE_BIN="$MOTHER_ROOT/fake-bin"
    mkdir -p "$_FAKE_BIN"
    export MOTHER_BIN_DIR="$_FAKE_BIN"
    # Keep gc bounded; the gc watchdog leaves a `sleep` behind.
    export MOTHER_GC_TIMEOUT=5
    _OUT="$MOTHER_ROOT/tick.out"
    _FAKE_PID="$MOTHER_ROOT/fake-sweep.pid"
}

teardown() {
    # Kill only processes this test started, by exact pid (never by pattern).
    local p
    for p in "$(cat "$_FAKE_PID" 2>/dev/null)" "$(cut -d' ' -f1 "$RUNNER_DIR/archive-sweep.pid" 2>/dev/null)"; do
        case "$p" in ''|*[!0-9]*) continue ;; esac
        kill -9 "$p" 2>/dev/null || true
    done
    teardown_mother_env
}

# Usage: install_fake_mother <body>   (body of `mother archive ...`; `mother gc` just echoes)
install_fake_mother() {
    local body="$1"
    {
        echo '#!/usr/bin/env bash'
        echo 'if [ "${1:-}" = "gc" ]; then echo "fake gc ran"; exit 0; fi'
        echo "$body"
    } > "$_FAKE_BIN/mother"
    chmod +x "$_FAKE_BIN/mother"
}

# Tick to a real file (not a pipe) so the detached sweep cannot hold a capture open.
_tick() { mother-runner --archive-tick >> "$_OUT" 2>&1; }

# Wait (<= $1 s) for the recorded sweep pid to die.
_wait_sweep_done() {
    local limit="${1:-20}" i=0 pid
    pid="$(cut -d' ' -f1 "$RUNNER_DIR/archive-sweep.pid" 2>/dev/null)"
    [ -n "$pid" ] || return 0
    while kill -0 "$pid" 2>/dev/null && [ "$i" -lt $((limit * 10)) ]; do
        sleep 0.1; i=$((i + 1))
    done
    ! kill -0 "$pid" 2>/dev/null
}

@test "archive: _maybe_archive returns promptly while a wedged sweep runs; marker and pid file exist" {
    install_fake_mother 'echo $$ > "'"$_FAKE_PID"'"; exec sleep 30'
    export MOTHER_ARCHIVE_INTERVAL=0 MOTHER_ARCHIVE_TIMEOUT=20

    local s e
    s=$(date +%s)
    _tick
    e=$(date +%s)
    [ $((e - s)) -lt 5 ]
    [ -f "$RUNNER_DIR/last-archive.ts" ]
    [ -f "$RUNNER_DIR/archive-sweep.pid" ]
    kill -0 "$(cut -d' ' -f1 "$RUNNER_DIR/archive-sweep.pid")"
}

@test "archive: a wedged sweep is killed at the timeout by the detached watchdog; pid file removed after" {
    install_fake_mother 'echo $$ > "'"$_FAKE_PID"'"; exec sleep 30'
    export MOTHER_ARCHIVE_INTERVAL=0 MOTHER_ARCHIVE_TIMEOUT=2

    _tick
    _wait_sweep_done 15
    grep -q "exceeded 2s" "$_OUT"
    # A later tick reaps the finished sweep (interval gate closed so none restarts).
    export MOTHER_ARCHIVE_INTERVAL=3600
    _tick
    [ ! -f "$RUNNER_DIR/archive-sweep.pid" ]
}

@test "archive: no second sweep starts while one is in flight, even with INTERVAL=0" {
    install_fake_mother 'echo x >> "'"$MOTHER_ROOT"'/starts"; echo $$ > "'"$_FAKE_PID"'"; exec sleep 30'
    export MOTHER_ARCHIVE_INTERVAL=0 MOTHER_ARCHIVE_TIMEOUT=20

    _tick
    sleep 1
    _tick
    sleep 1
    [ "$(wc -l < "$MOTHER_ROOT/starts" | tr -d ' ')" = "1" ]
    [ "$(grep -c 'running archive sweep' "$_OUT")" = "1" ]
}

@test "archive: a fast sweep is logged with the archive: prefix, gc runs after it, pid file gone" {
    install_fake_mother 'echo "archived: 1, teardown-only: 0, skipped: 0 (cutoff: 2000-01-01T00:00:00Z)"'
    export MOTHER_ARCHIVE_INTERVAL=0 MOTHER_ARCHIVE_TIMEOUT=10

    _tick
    _wait_sweep_done 15
    grep -q "running archive sweep" "$_OUT"
    grep -q "archive: archived: 1, teardown-only: 0, skipped: 0" "$_OUT"
    grep -q "gc: fake gc ran" "$_OUT"
    ! grep -q "exceeded" "$_OUT"
    export MOTHER_ARCHIVE_INTERVAL=3600
    _tick
    [ ! -f "$RUNNER_DIR/archive-sweep.pid" ]
}

@test "archive: the interval gate skips a sweep entirely when not due" {
    install_fake_mother 'echo "should not run"'
    echo "$(date +%s)" > "$RUNNER_DIR/last-archive.ts"
    export MOTHER_ARCHIVE_INTERVAL=3600

    _tick
    ! grep -q "running archive sweep" "$_OUT"
    ! grep -q "should not run" "$_OUT"
    [ ! -f "$RUNNER_DIR/archive-sweep.pid" ]
}

@test "archive: a stale pid file (dead pid) does not block a new sweep" {
    install_fake_mother 'echo "archived: 0"'
    export MOTHER_ARCHIVE_INTERVAL=0 MOTHER_ARCHIVE_TIMEOUT=10
    ( exit 0 ) & local dead=$!; wait "$dead"
    echo "$dead 1" > "$RUNNER_DIR/archive-sweep.pid"

    _tick
    _wait_sweep_done 15
    grep -q "running archive sweep" "$_OUT"
    grep -q "archive: archived: 0" "$_OUT"
}
