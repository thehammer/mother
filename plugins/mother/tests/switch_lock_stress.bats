#!/usr/bin/env bats
# switch_lock_stress.bats — mother#134: _switch_with_lock must give mutual exclusion under churn and
# never judge a live, young, owner-less lockdir (or one whose mtime is unreadable) stale.

load 'test_helper'

setup() { setup_mother_env; export MOTHER_NOTIFY_TRANSPORT=none; }
teardown() { teardown_mother_env; }

@test "stress: 8 switchers x 15 acquisitions never overlap, flip exactly once, and leave no lock behind" {
    local d="$BATS_TEST_TMPDIR/st" p pids=""
    mkdir -p "$d"; : > "$d/viol"; : > "$d/flips"
    cat > "$d/w.sh" <<'SH'
. "$MOTHER_LIB_DIR/state.sh"
# Atomic probes (bash noclobber = O_EXCL, a builtin): `mkdir` is deliberately not used as the detector, it is
# the very primitive under test (uutils mkdir reports success to both of two racing callers).
_crit() {
    ( set -C; echo "$$" > "$D/inside" ) 2>/dev/null || echo "overlap $$" >> "$D/viol"
    sleep 0.01   # a real hold time, so a takeover/overlap window exists
    # the "switch": read-compare-write; only the first holder may flip. The flip marker is an O_EXCL create,
    # so a second flip is counted, never missed.
    ( set -C; echo "$$" > "$D/flipped" ) 2>/dev/null && echo "flip $$" >> "$D/flips"
    rm -f "$D/inside"
}
for i in $(seq 1 15); do _switch_with_lock "$D/L.lockdir" stress 600 _crit || echo "timeout $$" >> "$D/viol"; done
SH
    for p in 1 2 3 4 5 6 7 8; do D="$d" bash "$d/w.sh" >/dev/null 2>&1 & pids="$pids $!"; done
    for p in $pids; do wait "$p"; done
    [ ! -s "$d/viol" ] || { cat "$d/viol" >&2; return 1; }
    [ "$(wc -l < "$d/flips" | tr -d ' ')" = "1" ]
    [ ! -e "$d/L.lockdir" ]
    [ ! -e "$d/L.lockdir.takeover" ]
}

@test "a mkdir that wrongly succeeds for a second caller (uutils coreutils race) still gives one holder" {
    local d="$BATS_TEST_TMPDIR/uu"; mkdir -p "$d"
    # The holder takes the lock with the real mkdir and keeps it for 3s.
    bash -c '. "$MOTHER_LIB_DIR/state.sh"; _switch_with_lock "$1/L.lockdir" t 200 sleep 3' _ "$d" &
    local holder=$!
    local i; for i in $(seq 1 100); do [ -s "$d/L.lockdir/owner" ] && break; sleep 0.05; done
    # The contender's mkdir reports success even though the dir exists (what uutils does when it loses a race).
    run bash -c '
        . "$MOTHER_LIB_DIR/state.sh"
        mkdir() { if [ "$1" = -p ]; then command mkdir "$@"; else command mkdir -p "$@"; fi; }
        _switch_with_lock "$1/L.lockdir" t 3 true' _ "$d"
    wait "$holder"
    [ "$status" -eq 1 ]
    [[ "$output" == *"could not acquire"* ]]
}

@test "a fresh owner-less lockdir is never taken over, even when its mtime cannot be read" {
    local d="$BATS_TEST_TMPDIR/un"; mkdir -p "$d/L.lockdir"
    run bash -c '
        . "$MOTHER_LIB_DIR/state.sh"
        _file_mtime() { echo 0; }   # the dir "vanished" mid-judgement
        _switch_with_lock "$1/L.lockdir" t 3 true' _ "$d"
    [ "$status" -eq 1 ]
    [[ "$output" == *"could not acquire"* ]]
    [ -d "$d/L.lockdir" ]
}

@test "release does not remove a lock another process now owns" {
    local d="$BATS_TEST_TMPDIR/rel"; mkdir -p "$d"
    run bash -c '
        . "$MOTHER_LIB_DIR/state.sh"
        _steal() { echo 99999999 > "$1/L.lockdir/owner"; }
        _switch_with_lock "$1/L.lockdir" t 3 _steal "$1"' _ "$d"
    [ "$status" -eq 0 ]
    [ "$(cat "$d/L.lockdir/owner")" = "99999999" ]
}

@test "an old owner-less lockdir is still taken over" {
    local d="$BATS_TEST_TMPDIR/old"; mkdir -p "$d/L.lockdir"
    touch -t 202001010000 "$d/L.lockdir"
    run bash -c '. "$MOTHER_LIB_DIR/state.sh"; _switch_with_lock "$1/L.lockdir" t 20 true' _ "$d"
    [ "$status" -eq 0 ]
    [ ! -e "$d/L.lockdir" ]
}

# --- the takeover path, driven deterministically with MOTHER_TEST_TAKEOVER_DELAY_S ----------------------
# _takeover_stale_lockdir judges (inode, owner, mtime), sleeps the test delay, then removes. These tests change
# the dir during the delay and assert the fresh lock is not removed.

@test "takeover: a lockdir that turns fresh mid-judgement (same inode, still owner-less) is not removed" {
    local d="$BATS_TEST_TMPDIR/tk1"; mkdir -p "$d/L.lockdir"
    touch -t 202001010000 "$d/L.lockdir"
    ( sleep 0.7; touch "$d/L.lockdir" ) &   # the same dir, now young: an inode-reusing holder that has not written its owner yet
    run bash -c '
        . "$MOTHER_LIB_DIR/state.sh"
        MOTHER_TEST_TAKEOVER_DELAY_S=1.5 _takeover_stale_lockdir "$1/L.lockdir" t' _ "$d"
    wait
    [ -d "$d/L.lockdir" ]
    [[ "$output" != *"took over"* ]]
}

@test "takeover: a fresh lockdir with an owner swapped in mid-judgement survives" {
    local d="$BATS_TEST_TMPDIR/tk2"; mkdir -p "$d/L.lockdir"
    touch -t 202001010000 "$d/L.lockdir"
    sleep 30 & local live=$!
    ( sleep 0.7; rmdir "$d/L.lockdir"; mkdir "$d/L.lockdir"; echo "$live" > "$d/L.lockdir/owner" ) &
    run bash -c '
        . "$MOTHER_LIB_DIR/state.sh"
        MOTHER_TEST_TAKEOVER_DELAY_S=1.5 _takeover_stale_lockdir "$1/L.lockdir" t' _ "$d"
    wait %2 2>/dev/null || true
    kill "$live" 2>/dev/null || true
    [ "$(cat "$d/L.lockdir/owner")" = "$live" ]
}

@test "takeover: an owner-less stale lockdir whose holder writes its owner mid-judgement is not removed (rmdir only)" {
    local d="$BATS_TEST_TMPDIR/tk3"; mkdir -p "$d/L.lockdir"
    touch -t 202001010000 "$d/L.lockdir"
    ( sleep 0.7; echo 4242 > "$d/L.lockdir/owner" ) &
    run bash -c '
        . "$MOTHER_LIB_DIR/state.sh"
        MOTHER_TEST_TAKEOVER_DELAY_S=1.5 _takeover_stale_lockdir "$1/L.lockdir" t' _ "$d"
    wait
    [ "$(cat "$d/L.lockdir/owner")" = "4242" ]
}

@test "takeover: an unreadable mtime (0) never makes an owner-less lockdir look ancient" {
    local d="$BATS_TEST_TMPDIR/tk4"; mkdir -p "$d/L.lockdir"
    run bash -c '
        . "$MOTHER_LIB_DIR/state.sh"
        _file_mtime() { echo 0; }
        _takeover_stale_lockdir "$1/L.lockdir" t' _ "$d"
    [ -d "$d/L.lockdir" ]
}

@test "takeover mutex: an owner-less mutex with an unreadable mtime is not removed as ancient" {
    local d="$BATS_TEST_TMPDIR/tk5"; mkdir -p "$d/L.lockdir.takeover"
    run bash -c '
        . "$MOTHER_LIB_DIR/state.sh"
        _file_mtime() { echo 0; }
        _takeover_mutex_acquire "$1/L.lockdir"' _ "$d"
    [ "$status" -eq 1 ]
    [ -d "$d/L.lockdir.takeover" ]
}

@test "takeover mutex: release does not remove a mutex another process now owns" {
    local d="$BATS_TEST_TMPDIR/tk6"; mkdir -p "$d/L.lockdir.takeover"; echo 99999999 > "$d/L.lockdir.takeover/owner"
    run bash -c '. "$MOTHER_LIB_DIR/state.sh"; _takeover_mutex_release "$1/L.lockdir"' _ "$d"
    [ "$(cat "$d/L.lockdir.takeover/owner")" = "99999999" ]
}

@test "release: an empty owner file is not ours when our own owner write succeeded" {
    local d="$BATS_TEST_TMPDIR/rel2"; mkdir -p "$d"
    run bash -c '
        . "$MOTHER_LIB_DIR/state.sh"
        _blank() { : > "$1/L.lockdir/owner"; }   # another holder re-created the dir; its owner is not written yet
        _switch_with_lock "$1/L.lockdir" t 3 _blank "$1"' _ "$d"
    [ "$status" -eq 0 ]
    [ -d "$d/L.lockdir" ]
}
