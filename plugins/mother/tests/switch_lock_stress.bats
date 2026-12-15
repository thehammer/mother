#!/usr/bin/env bats
# switch_lock_stress.bats — mother#134: _switch_with_lock must give mutual exclusion under churn and
# never judge a live, young, owner-less lockdir (or one whose mtime is unreadable) stale.

load 'test_helper'

setup() { setup_mother_env; export MOTHER_NOTIFY_TRANSPORT=none; }
teardown() { teardown_mother_env; }

@test "stress: 8 switchers x 15 acquisitions never overlap, flip exactly once each, and leave no lock behind" {
    local d="$BATS_TEST_TMPDIR/st" p pids=""
    mkdir -p "$d"; : > "$d/viol"; : > "$d/flips"
    cat > "$d/w.sh" <<'SH'
. "$MOTHER_LIB_DIR/state.sh"
_crit() {
    [ -e "$D/inside" ] && echo "overlap $$" >> "$D/viol"
    : > "$D/inside"
    # the "switch": read-compare-write, only the first holder may flip
    if [ ! -e "$D/flipped" ]; then : > "$D/flipped"; echo "flip $$" >> "$D/flips"; fi
    rm -f "$D/inside"
}
for i in $(seq 1 15); do _switch_with_lock "$D/L.lockdir" stress 400 _crit || echo "timeout $$" >> "$D/viol"; done
SH
    for p in 1 2 3 4 5 6 7 8; do D="$d" bash "$d/w.sh" >/dev/null 2>&1 & pids="$pids $!"; done
    for p in $pids; do wait "$p"; done
    [ ! -s "$d/viol" ] || { cat "$d/viol" >&2; return 1; }
    [ "$(wc -l < "$d/flips" | tr -d ' ')" = "1" ]
    [ ! -e "$d/L.lockdir" ]
    [ ! -e "$d/L.lockdir.takeover" ]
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
