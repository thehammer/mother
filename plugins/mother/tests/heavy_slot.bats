#!/usr/bin/env bats
# heavy_slot.bats — machine-wide heavy-work slots (`mother-heavy-slot`, `mother heavy`).
#
# Contract under test (behaviour + the documented on-disk layout only):
#   mother-heavy-slot <class> [--timeout SECS] [--note TEXT] -- <command...>
#   classes xcode | swift (alias of xcode) | rust | heavy; limit 0 = unlimited
#   $RUNNER_DIR/heavy-slots/<pool>/slot-<i>/owner   (pid TAB lstart TAB epoch TAB class TAB job TAB label)
#   $RUNNER_DIR/heavy-slots/<pool>/waiters/<epoch>-<pid>
#   $RUNNER_DIR/heavy-slots/log
#   mother status | mother doctor | mother heavy status|prune
#
# Hygiene: every background process this file starts is recorded in $PIDS and
# killed by exact pid in teardown. Nothing is ever killed by pattern. Tests
# run against a temp MOTHER_ROOT (setup_mother_env), never ~/.mother.

bats_require_minimum_version 1.5.0
load 'test_helper'

setup() {
    setup_mother_env
    unset MOTHER_HEAVY_XCODE_LIMIT MOTHER_HEAVY_RUST_LIMIT MOTHER_HEAVY_HEAVY_LIMIT \
          MOTHER_HEAVY_MAX_WAIT_S MOTHER_HEAVY_HELD MOTHER_HEAVY_STATUS_FILE \
          MOTHER_HEAVY_OWNERLESS_GRACE_S MOTHER_JOB_ID
    export MOTHER_HEAVY_POLL_S=0.2
    SLOTS="$RUNNER_DIR/heavy-slots"
    LOG="$SLOTS/log"
    IO="$MOTHER_ROOT/io"
    PIDS="$MOTHER_ROOT/pids"
    TS="$MOTHER_ROOT/ts"
    mkdir -p "$IO" "$TS"
    : > "$PIDS"

    # timed <tag>: records start/end (epoch seconds, fractional) and takes ~1s.
    cat > "$_MOCK_BIN/timed" <<'SH'
#!/usr/bin/env bash
python3 -c 'import time;print(time.time())' > "$MOTHER_ROOT/ts/$1.start"
sleep "${2:-1}"
python3 -c 'import time;print(time.time())' > "$MOTHER_ROOT/ts/$1.end"
SH
    # hold <secs> [pidfile]: a long-running command that records its own pid
    # (so teardown, or the test, can end it by exact pid).
    cat > "$_MOCK_BIN/hold" <<'SH'
#!/usr/bin/env bash
echo $$ >> "$MOTHER_ROOT/pids"
[ -n "${2:-}" ] && echo $$ > "$2"
exec sleep "${1:-30}"
SH
    # sigchild: traps TERM/INT, leaves a marker, exits 0. Its sleep is recorded for teardown.
    cat > "$_MOCK_BIN/sigchild" <<'SH'
#!/usr/bin/env bash
echo $$ >> "$MOTHER_ROOT/pids"
trap 'echo TERM >> "$MARKER"; exit 0' TERM
trap 'echo INT >> "$MARKER"; exit 0' INT
sleep 30 &
echo $! >> "$MOTHER_ROOT/pids"
echo ready > "$READY"
wait
SH
    chmod +x "$_MOCK_BIN/timed" "$_MOCK_BIN/hold" "$_MOCK_BIN/sigchild"
}

teardown() {
    chmod 755 "$RUNNER_DIR" 2>/dev/null || true
    if [ -f "$PIDS" ]; then
        while read -r p; do
            [ -n "$p" ] || continue
            kill -9 "$p" 2>/dev/null || true
            wait "$p" 2>/dev/null || true
        done < "$PIDS"
    fi
    teardown_mother_env
}

# ---------------------------------------------------------------------------
# helpers

# A zombie (exited, not yet waited) counts as dead.
_alive() {
    kill -0 "$1" 2>/dev/null || return 1
    local s
    s=$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')
    [ -n "$s" ] && [ "${s#Z}" = "$s" ]
}

# _bg <name> <cmd...> — start in the background; pid in $BGPID; output in $IO/<name>.{out,err}.
_bg() {
    local name="$1"; shift
    "$@" >"$IO/$name.out" 2>"$IO/$name.err" 3>&- </dev/null &
    BGPID=$!
    echo "$BGPID" >> "$PIDS"
}

# _finish <pid> <secs> — wait (bounded) for a background pid to exit; exit status in $RC.
_finish() {
    local i=0 n=$(( $2 * 10 ))
    while _alive "$1"; do
        i=$((i + 1))
        if [ "$i" -gt "$n" ]; then echo "pid $1 still running after $2 s" >&2; return 1; fi
        sleep 0.1
    done
    RC=0
    wait "$1" || RC=$?
    return 0
}

# _until <secs> <cmd...> — poll until the command succeeds.
_until() {
    local n=$(( $1 * 10 )) i=0
    shift
    until "$@"; do
        i=$((i + 1))
        [ "$i" -le "$n" ] || return 1
        sleep 0.1
    done
}

_has_owner()  { [ -s "$SLOTS/$1/slot-$2/owner" ]; }
_has_ticket() { [ -n "$(ls "$SLOTS/$1/waiters" 2>/dev/null)" ]; }
_has_lines()  { [ -f "$1" ] && [ "$(grep -c . "$1")" -ge "$2" ]; }

# _hold_slot <class> [env...] — a helper holding a slot for 30 s; $HOLDER = its pid.
_hold_slot() {
    local class="$1"; shift
    _bg holder env "$@" mother-heavy-slot "$class" -- hold 30
    HOLDER=$BGPID
}

_dead_pid() { sleep 0 & local p=$!; wait "$p"; echo "$p"; }

_lstart() { ps -o lstart= -p "$1" | tr -s ' ' | sed 's/^ //; s/ $//'; }

# _write_owner <slot-dir> <pid> <lstart> <class> <job> <label>
_write_owner() {
    mkdir -p "$1"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$2" "$3" "$(date +%s)" "$4" "$5" "$6" > "$1/owner"
}

# _no_overlap <tagA> <tagB> — timed intervals do not overlap.
_no_overlap() {
    python3 -c '
import sys
d, x, y = sys.argv[1:4]
def r(t, k): return float(open("%s/%s.%s" % (d, t, k)).read())
a = (r(x, "start"), r(x, "end")); b = (r(y, "start"), r(y, "end"))
sys.exit(0 if a[1] <= b[0] or b[1] <= a[0] else 1)' "$TS" "$1" "$2"
}

# _tree_snapshot — every path under the slot tree plus owner/ticket contents.
_tree_snapshot() {
    find "$SLOTS" 2>/dev/null | sort
    find "$SLOTS" -type f \( -name owner -o -path '*waiters/*' \) 2>/dev/null | sort | while read -r f; do
        printf '%s: ' "$f"; cat "$f"
    done
}

# ---------------------------------------------------------------------------
# serialization and pools

@test "limit 1 serializes two concurrent xcode runs" {
    export MOTHER_HEAVY_XCODE_LIMIT=1
    _bg a mother-heavy-slot xcode -- timed a; pa=$BGPID
    _bg b mother-heavy-slot xcode -- timed b; pb=$BGPID
    _finish "$pa" 15; [ "$RC" -eq 0 ]
    _finish "$pb" 15; [ "$RC" -eq 0 ]
    [ -f "$TS/a.end" ] && [ -f "$TS/b.end" ]
    _no_overlap a b
}

@test "four helpers released at the same instant never exceed a limit of 1" {
    # The fixed slot index is what keeps the limit race-free: helpers that all read "1 free" at once
    # still contend for the same `slot-1` mkdir, so only one wins. A barrier lines the four up.
    export MOTHER_HEAVY_XCODE_LIMIT=1
    cat > "$_MOCK_BIN/racer" <<'SH'
#!/usr/bin/env bash
while [ ! -f "$MOTHER_ROOT/go" ]; do sleep 0.01; done
exec mother-heavy-slot xcode -- timed "$1" 0.5
SH
    chmod +x "$_MOCK_BIN/racer"
    local n pids=""
    for n in r1 r2 r3 r4; do _bg "$n" racer "$n"; pids="$pids $BGPID"; done
    sleep 0.3
    touch "$MOTHER_ROOT/go"
    for n in $pids; do _finish "$n" 30; [ "$RC" -eq 0 ]; done
    local x y
    for x in r1 r2 r3 r4; do
        for y in r1 r2 r3 r4; do
            [ "$x" \< "$y" ] || continue
            _no_overlap "$x" "$y"
        done
    done
}

@test "swift and xcode share one pool" {
    export MOTHER_HEAVY_XCODE_LIMIT=1
    _bg a mother-heavy-slot swift -- timed a; pa=$BGPID
    _bg b mother-heavy-slot xcode -- timed b; pb=$BGPID
    _finish "$pa" 15; [ "$RC" -eq 0 ]
    _finish "$pb" 15; [ "$RC" -eq 0 ]
    _no_overlap a b
}

@test "rust limit 2 lets two run together and makes a third wait" {
    export MOTHER_HEAVY_RUST_LIMIT=2
    _bg a mother-heavy-slot rust -- timed a 2; pa=$BGPID
    _bg b mother-heavy-slot rust -- timed b 2; pb=$BGPID
    _until 5 test -f "$TS/a.start"
    _until 5 test -f "$TS/b.start"
    _bg c mother-heavy-slot rust -- timed c 0; pc=$BGPID
    _finish "$pa" 15; _finish "$pb" 15; _finish "$pc" 15
    # a and b overlapped...
    run _no_overlap a b
    [ "$status" -ne 0 ]
    # ...and c only started once one of them had finished.
    python3 -c '
import sys
d = sys.argv[1]
def r(t, k): return float(open("%s/%s.%s" % (d, t, k)).read())
sys.exit(0 if r("c", "start") >= min(r("a", "end"), r("b", "end")) else 1)' "$TS"
}

@test "limit 0 runs immediately and creates no slot directory" {
    export MOTHER_HEAVY_XCODE_LIMIT=0
    _bg holder mother-heavy-slot xcode -- hold 30
    sleep 0.5
    run --separate-stderr mother-heavy-slot xcode --timeout 0 -- echo ok
    [ "$status" -eq 0 ]
    [ "$output" = "ok" ]
    [ -z "$(find "$SLOTS" -name 'slot-*' 2>/dev/null)" ]
}

# ---------------------------------------------------------------------------
# pass-through and usage

@test "the command's exit status passes through" {
    run mother-heavy-slot heavy -- bash -c 'exit 3'
    [ "$status" -eq 3 ]
}

@test "stdin passes through to the command" {
    run bash -c 'printf hi | mother-heavy-slot heavy -- cat'
    [ "$status" -eq 0 ]
    [ "$output" = "hi" ]
}

@test "an unknown class exits 64 and runs nothing" {
    run mother-heavy-slot bogus -- touch "$MOTHER_ROOT/ran"
    [ "$status" -eq 64 ]
    [ ! -e "$MOTHER_ROOT/ran" ]
}

@test "a missing command exits 64" {
    run mother-heavy-slot xcode
    [ "$status" -eq 64 ]
}

@test "mother heavy <class> -- cmd behaves like the helper" {
    run mother heavy rust -- bash -c 'echo via-heavy; exit 5'
    [ "$status" -eq 5 ]
    [ "$output" = "via-heavy" ]
}

# ---------------------------------------------------------------------------
# stale owners

@test "a kill -9 holder's slot is reclaimed by the next waiter (why=dead)" {
    export MOTHER_HEAVY_XCODE_LIMIT=1
    _hold_slot xcode
    _until 5 _has_owner xcode 1
    kill -9 "$HOLDER"
    wait "$HOLDER" 2>/dev/null || true   # reap, so the dead pid is not a zombie
    run --separate-stderr mother-heavy-slot xcode --timeout 8 -- echo got
    [ "$status" -eq 0 ]
    [ "$output" = "got" ]
    grep -Eq ' reclaimed pool=xcode .*why=dead' "$LOG"
}

@test "an owner whose pid was reused by another process is reclaimed (why=pid-reuse) without touching that process" {
    export MOTHER_HEAVY_XCODE_LIMIT=1
    _bg other hold 30 "$MOTHER_ROOT/other.pid"
    _until 5 test -s "$MOTHER_ROOT/other.pid"
    other=$(cat "$MOTHER_ROOT/other.pid")
    _write_owner "$SLOTS/xcode/slot-1" "$other" "Mon Jan  1 00:00:00 2001" xcode - "stale build"
    run --separate-stderr mother-heavy-slot xcode --timeout 8 -- echo got
    [ "$status" -eq 0 ]
    [ "$output" = "got" ]
    grep -Eq ' reclaimed pool=xcode .*why=pid-reuse' "$LOG"
    _alive "$other"
}

@test "an ownerless slot dir is only reclaimed after the grace period (why=ownerless)" {
    export MOTHER_HEAVY_XCODE_LIMIT=1 MOTHER_HEAVY_OWNERLESS_GRACE_S=2
    mkdir -p "$SLOTS/xcode/slot-1"
    run --separate-stderr mother-heavy-slot xcode --timeout 1 -- echo ran
    [ "$status" -eq 75 ]
    [[ "$output" != *ran* ]]
    [ -d "$SLOTS/xcode/slot-1" ]
    run --separate-stderr mother-heavy-slot xcode --timeout 8 -- echo ran
    [ "$status" -eq 0 ]
    [ "$output" = "ran" ]
    grep -Eq ' reclaimed pool=xcode .*why=ownerless' "$LOG"
}

@test "a live holder is never stolen: the waiter times out with 75 and the slot is untouched" {
    export MOTHER_HEAVY_XCODE_LIMIT=1
    _hold_slot xcode
    _until 5 _has_owner xcode 1
    before=$(cat "$SLOTS/xcode/slot-1/owner")
    run --separate-stderr env MOTHER_HEAVY_STATUS_FILE="$MOTHER_ROOT/sf" \
        mother-heavy-slot xcode --timeout 1 -- touch "$MOTHER_ROOT/ran"
    [ "$status" -eq 75 ]
    [ ! -e "$MOTHER_ROOT/ran" ]
    [[ "$stderr" == *"heavy slot xcode: gave up after"* ]]
    [[ "$stderr" == *"command not run"* ]]
    [ -d "$SLOTS/xcode/slot-1" ]
    [ "$(cat "$SLOTS/xcode/slot-1/owner")" = "$before" ]
    grep -q timeout "$MOTHER_ROOT/sf"
    [ -z "$(ls "$SLOTS/xcode/waiters" 2>/dev/null)" ]
    grep -Eq ' timeout pool=xcode ' "$LOG"
    _alive "$HOLDER"
}

@test "--timeout 0 on a busy pool exits 75 at once" {
    export MOTHER_HEAVY_XCODE_LIMIT=1
    _hold_slot xcode
    _until 5 _has_owner xcode 1
    t0=$(date +%s)
    run --separate-stderr mother-heavy-slot xcode --timeout 0 -- touch "$MOTHER_ROOT/ran"
    t1=$(date +%s)
    [ "$status" -eq 75 ]
    [ ! -e "$MOTHER_ROOT/ran" ]
    [ $((t1 - t0)) -le 1 ]
}

# ---------------------------------------------------------------------------
# signals

@test "TERM to the helper is forwarded to the command, releases the slot and exits 143" {
    export MOTHER_HEAVY_XCODE_LIMIT=1 MARKER="$MOTHER_ROOT/marker" READY="$MOTHER_ROOT/ready"
    _bg h mother-heavy-slot xcode -- sigchild; h=$BGPID
    _until 5 test -f "$READY"
    _has_owner xcode 1
    kill -TERM "$h"
    _finish "$h" 8
    [ "$RC" -eq 143 ]
    grep -q TERM "$MARKER"
    [ ! -d "$SLOTS/xcode/slot-1" ]
}

@test "INT to the helper is forwarded to the command, releases the slot and exits 130" {
    export MOTHER_HEAVY_XCODE_LIMIT=1 MARKER="$MOTHER_ROOT/marker" READY="$MOTHER_ROOT/ready"
    # A `&` job of a non-interactive shell ignores SIGINT; restore the default first.
    _bg h python3 -c 'import signal,os,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
        mother-heavy-slot xcode -- sigchild
    h=$BGPID
    _until 5 test -f "$READY"
    _has_owner xcode 1
    kill -INT "$h"
    _finish "$h" 8
    [ "$RC" -eq 130 ]
    grep -q INT "$MARKER"
    [ ! -d "$SLOTS/xcode/slot-1" ]
}

# ---------------------------------------------------------------------------
# re-entrancy and messages

@test "a command that already holds the pool can nest another helper on it without deadlock" {
    export MOTHER_HEAVY_XCODE_LIMIT=1
    run mother-heavy-slot xcode -- mother-heavy-slot swift --timeout 2 -- echo inner
    [ "$status" -eq 0 ]
    [ "$output" = "inner" ]
}

@test "the held pool list is exported to the command" {
    run mother-heavy-slot xcode -- bash -c 'echo "$MOTHER_HEAVY_HELD"'
    [ "$status" -eq 0 ]
    [[ "$output" == *xcode* ]]
}

@test "a waiter prints exactly one waiting line and one got line, naming the pool and holder" {
    export MOTHER_HEAVY_XCODE_LIMIT=1
    _bg holder env MOTHER_JOB_ID=abc mother-heavy-slot xcode -- hold 2
    _until 5 _has_owner xcode 1
    run --separate-stderr mother-heavy-slot swift -- true
    [ "$status" -eq 0 ]
    [ "$(printf '%s\n' "$stderr" | grep -c '^waiting for heavy slot xcode: held by ')" -eq 1 ]
    [ "$(printf '%s\n' "$stderr" | grep -c '^got heavy slot xcode after [0-9]*s')" -eq 1 ]
    [[ "$stderr" =~ held\ by\ (job\ )?abc\ for ]]
}

@test "the fast path (free slot) writes nothing to stderr and leaves no ticket" {
    run --separate-stderr mother-heavy-slot swift -- true
    [ "$status" -eq 0 ]
    [ -z "$stderr" ]
    [ -z "$(find "$SLOTS" -path '*waiters/*' -type f 2>/dev/null)" ]
}

# ---------------------------------------------------------------------------
# queueing

@test "waiters are served first-come first-served" {
    export MOTHER_HEAVY_XCODE_LIMIT=1
    order="$MOTHER_ROOT/order"
    _bg holder mother-heavy-slot xcode -- hold 30 "$MOTHER_ROOT/holder.pid"
    _until 5 _has_owner xcode 1
    _until 5 test -s "$MOTHER_ROOT/holder.pid"
    for w in A B C; do
        _bg "w$w" mother-heavy-slot xcode -- bash -c "echo $w >> '$order'; sleep 0.3"
        sleep 1.2
    done
    kill -TERM "$(cat "$MOTHER_ROOT/holder.pid")"
    _until 15 _has_lines "$order" 3
    [ "$(tr '\n' ' ' < "$order")" = "A B C " ]
}

@test "a waiter starts within one poll interval plus a second of the holder finishing" {
    export MOTHER_HEAVY_XCODE_LIMIT=1
    _bg holder mother-heavy-slot xcode -- bash -c 'sleep 1.5; python3 -c "import time;print(time.time())" > "$MOTHER_ROOT/ts/holder.end"'
    _until 5 _has_owner xcode 1
    _bg waiter mother-heavy-slot xcode -- bash -c 'python3 -c "import time;print(time.time())" > "$MOTHER_ROOT/ts/waiter.start"'
    _until 10 test -s "$TS/waiter.start"
    python3 -c '
import sys
d = sys.argv[1]
def r(n): return float(open(d + "/" + n).read())
sys.exit(0 if r("waiter.start") - r("holder.end") < 1.2 else 1)' "$TS"
}

@test "a waiting helper polls on a bounded interval instead of spinning" {
    # A busy loop would call `sleep` (or anything else) thousands of times; a
    # 0.2 s poll over ~2 s is ~10 calls. A `sleep` shim records its parent pid,
    # and we count the calls whose parent is the waiter helper itself.
    export MOTHER_HEAVY_XCODE_LIMIT=1
    real_sleep=$(command -v sleep)
    cat > "$_MOCK_BIN/sleep" <<SH
#!/usr/bin/env bash
echo "\$PPID" >> "$MOTHER_ROOT/sleep-calls"
exec "$real_sleep" "\$@"
SH
    chmod +x "$_MOCK_BIN/sleep"
    _bg holder mother-heavy-slot xcode -- hold 2.5
    _until 5 _has_owner xcode 1
    _bg waiter mother-heavy-slot xcode -- true; w=$BGPID
    _finish "$w" 10
    [ "$RC" -eq 0 ]
    calls=$(grep -c "^${w}\$" "$MOTHER_ROOT/sleep-calls" || true)
    [ "$calls" -le 20 ]
}

# ---------------------------------------------------------------------------
# fail open

@test "if the slot tree cannot be created the command still runs, unslotted, with one warning" {
    if [ "$(id -u)" -eq 0 ]; then skip "root ignores directory permissions"; fi
    chmod 500 "$RUNNER_DIR"
    run --separate-stderr mother-heavy-slot xcode -- bash -c 'echo ran; exit 4'
    chmod 755 "$RUNNER_DIR"
    [ "$status" -eq 4 ]
    [ "$output" = "ran" ]
    [ "$(printf '%s\n' "$stderr" | grep -c 'running unslotted')" -eq 1 ]
    [ "$(printf '%s\n' "$stderr" | grep -c .)" -eq 1 ]
}

# ---------------------------------------------------------------------------
# config

@test "a limit in config.env is honoured" {
    printf 'MOTHER_HEAVY_RUST_LIMIT=1\n' > "$MOTHER_ROOT/config.env"
    _bg a mother-heavy-slot rust -- timed a; pa=$BGPID
    _bg b mother-heavy-slot rust -- timed b; pb=$BGPID
    _finish "$pa" 15; _finish "$pb" 15
    _no_overlap a b
}

@test "an environment limit beats config.env" {
    printf 'MOTHER_HEAVY_RUST_LIMIT=1\n' > "$MOTHER_ROOT/config.env"
    export MOTHER_HEAVY_RUST_LIMIT=0
    _bg holder mother-heavy-slot rust -- hold 30
    sleep 0.5
    run --separate-stderr mother-heavy-slot rust --timeout 0 -- echo ok
    [ "$status" -eq 0 ]
    [ "$output" = "ok" ]
}

# ---------------------------------------------------------------------------
# surfaces

_hold_and_wait_for_status() {
    export MOTHER_HEAVY_XCODE_LIMIT=1
    _bg holder env MOTHER_JOB_ID=abc mother-heavy-slot swift --note "swift test" -- hold 30
    HOLDER=$BGPID
    _until 5 _has_owner xcode 1
    _bg waiter mother-heavy-slot xcode --note waiting-one -- true
    _until 5 _has_ticket xcode
}

@test "mother status --format json lists holders and waiters per pool" {
    _hold_and_wait_for_status
    run mother status --format json
    [ "$status" -eq 0 ]
    j=$(printf '%s' "$output" | jq -c '.heavy_slots')
    [ "$(printf '%s' "$j" | jq '.pools.xcode.limit')" = "1" ]
    [ "$(printf '%s' "$j" | jq '.pools.rust.limit')" = "2" ]
    [ "$(printf '%s' "$j" | jq '.pools.heavy.limit')" = "2" ]
    printf '%s' "$j" | jq -e '.pools.xcode.classes | index("swift") != null and index("xcode") != null' >/dev/null
    [ "$(printf '%s' "$j" | jq -r '.pools.xcode.holders[0].job_id')" = "abc" ]
    [ "$(printf '%s' "$j" | jq -r '.pools.xcode.holders[0].class')" = "swift" ]
    [ "$(printf '%s' "$j" | jq -r '.pools.xcode.holders[0].label')" = "swift test" ]
    [ "$(printf '%s' "$j" | jq '.pools.xcode.holders[0].slot')" = "1" ]
    [ "$(printf '%s' "$j" | jq '.pools.xcode.holders[0].stale')" = "false" ]
    [ "$(printf '%s' "$j" | jq '.pools.xcode.holders[0].pid')" = "$HOLDER" ]
    [ "$(printf '%s' "$j" | jq '.pools.xcode.waiters | length')" = "1" ]
    [ "$(printf '%s' "$j" | jq -r '.pools.xcode.waiters[0].label')" = "waiting-one" ]
    [ "$(printf '%s' "$j" | jq '.pools.rust.holders | length')" = "0" ]
    [ "$(printf '%s' "$j" | jq '.writable')" = "true" ]
    [ -n "$(printf '%s' "$j" | jq -r '.dir')" ]
}

@test "mother status text shows a one-line heavy slots summary" {
    _hold_and_wait_for_status
    run mother status
    [ "$status" -eq 0 ]
    line=$(printf '%s\n' "$output" | grep '^heavy slots: xcode 1/1' | head -n1)
    [ -n "$line" ]
    [[ "$line" == *abc* ]]
    [[ "$line" == *"1 waiting"* ]]
    [[ "$line" == *"rust 0/2"* ]]
}

@test "mother heavy status --format json prints the same object as mother status" {
    _hold_and_wait_for_status
    norm='del(.pools[].holders[].age_s, .pools[].waiters[].waited_s)'
    run mother status --format json
    a=$(printf '%s' "$output" | jq -S ".heavy_slots | $norm")
    run mother heavy status --format json
    [ "$status" -eq 0 ]
    b=$(printf '%s' "$output" | jq -S "$norm")
    [ "$a" = "$b" ]
}

@test "mother doctor flags a dead-owner slot as STALE and reports the slot dir writable" {
    dead=$(_dead_pid)
    _write_owner "$SLOTS/xcode/slot-1" "$dead" "Mon Jan  1 00:00:00 2001" xcode dead-job "old build"
    _bg holder env MOTHER_JOB_ID=abc mother-heavy-slot rust -- hold 30
    _until 5 _has_owner rust 1
    run mother doctor
    [[ "$output" == *STALE* ]]
    [[ "$output" == *dead-job* || "$output" == *"old build"* ]]
    [[ "$output" == *abc* ]]
    [[ "$output" == *"slot dir writable: yes"* ]]
}

@test "status, heavy status and doctor never modify the slot tree" {
    export MOTHER_HEAVY_XCODE_LIMIT=2
    dead=$(_dead_pid)
    _bg holder mother-heavy-slot xcode -- hold 30
    _until 5 _has_owner xcode 1
    _write_owner "$SLOTS/xcode/slot-2" "$dead" "Mon Jan  1 00:00:00 2001" xcode - "old build"
    mkdir -p "$SLOTS/xcode/waiters"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$dead" "Mon Jan  1 00:00:00 2001" 1 xcode - ghost \
        > "$SLOTS/xcode/waiters/0000000001-$dead"
    before=$(_tree_snapshot)
    run mother status
    run mother status --format json
    run mother heavy status
    run mother heavy status --format json
    run mother doctor
    after=$(_tree_snapshot)
    [ "$before" = "$after" ]
}

@test "mother heavy prune removes a stale slot and a stale ticket but never a live holder" {
    export MOTHER_HEAVY_XCODE_LIMIT=2
    dead=$(_dead_pid)
    _bg holder mother-heavy-slot xcode -- hold 30
    HOLDER=$BGPID
    _until 5 _has_owner xcode 1
    live_owner=$(cat "$SLOTS/xcode/slot-1/owner")
    _write_owner "$SLOTS/xcode/slot-2" "$dead" "Mon Jan  1 00:00:00 2001" xcode - "old build"
    mkdir -p "$SLOTS/xcode/waiters"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$dead" "Mon Jan  1 00:00:00 2001" 1 xcode - ghost \
        > "$SLOTS/xcode/waiters/0000000001-$dead"
    run mother heavy prune
    [ "$status" -eq 0 ]
    [ ! -d "$SLOTS/xcode/slot-2" ]
    [ ! -e "$SLOTS/xcode/waiters/0000000001-$dead" ]
    [ -d "$SLOTS/xcode/slot-1" ]
    [ "$(cat "$SLOTS/xcode/slot-1/owner")" = "$live_owner" ]
    _alive "$HOLDER"
}

# ---------------------------------------------------------------------------
# review regressions (the turnstile must stay safe across processes that differ)

@test "a live holder started under another TZ is never mistaken for pid reuse" {
    # lstart is local time; a holder and a waiter with different TZ must still agree it is the same process.
    export MOTHER_HEAVY_XCODE_LIMIT=1
    _bg holder env TZ=UTC mother-heavy-slot xcode -- hold 30; HOLDER=$BGPID
    _until 5 _has_owner xcode 1
    before=$(cat "$SLOTS/xcode/slot-1/owner")
    run --separate-stderr env TZ=Asia/Tokyo mother-heavy-slot xcode --timeout 1 -- touch "$MOTHER_ROOT/ran"
    [ "$status" -eq 75 ]
    [ ! -e "$MOTHER_ROOT/ran" ]
    [ "$(cat "$SLOTS/xcode/slot-1/owner")" = "$before" ]
    ! grep -q ' reclaimed ' "$LOG"
    run env TZ=Asia/Tokyo mother heavy prune
    [ -d "$SLOTS/xcode/slot-1" ]
    _alive "$HOLDER"
}

@test "an ownerless reclaim mutex left by a killed reclaimer does not block the pool" {
    export MOTHER_HEAVY_XCODE_LIMIT=1 MOTHER_HEAVY_OWNERLESS_GRACE_S=1
    mkdir -p "$SLOTS/xcode/.reclaim"
    _write_owner "$SLOTS/xcode/slot-1" "$(_dead_pid)" "Mon Jan  1 00:00:00 2001" xcode - dead
    run --separate-stderr mother-heavy-slot xcode --timeout 10 -- echo ran
    [ "$status" -eq 0 ]
    [ "$output" = "ran" ]
    grep -Eq ' reclaimed pool=xcode .*why=dead' "$LOG"
    [ ! -d "$SLOTS/xcode/.reclaim" ]
}

@test "a stale slot that cannot be removed makes the helper fail open instead of waiting" {
    export MOTHER_HEAVY_XCODE_LIMIT=1
    _write_owner "$SLOTS/xcode/slot-1" "$(_dead_pid)" "Mon Jan  1 00:00:00 2001" xcode - dead
    : > "$SLOTS/xcode/slot-1/.DS_Store"
    run --separate-stderr mother-heavy-slot xcode --timeout 30 -- bash -c 'echo ran; exit 6'
    [ "$status" -eq 6 ]
    [ "$output" = "ran" ]
    [ "$(printf '%s\n' "$stderr" | grep -c 'running unslotted')" -eq 1 ]
    run mother heavy prune
    [[ "$output" == *"could not remove stale slot xcode/slot-1"* ]]
}

@test "TERM reaches the command's descendants too, so the build stops before the slot is released" {
    export MOTHER_HEAVY_XCODE_LIMIT=1
    _bg h mother-heavy-slot xcode -- bash -c "sleep 30 & echo \$! > '$MOTHER_ROOT/gc'; wait"; h=$BGPID
    _until 5 test -s "$MOTHER_ROOT/gc"
    gc=$(cat "$MOTHER_ROOT/gc"); echo "$gc" >> "$PIDS"
    kill -TERM "$h"
    _finish "$h" 15
    [ "$RC" -eq 143 ]
    [ ! -d "$SLOTS/xcode/slot-1" ]
    ! _alive "$gc"
}

@test "MOTHER_HEAVY_STATUS_FILE is not passed on to the command" {
    run env MOTHER_HEAVY_STATUS_FILE="$MOTHER_ROOT/sf" mother-heavy-slot heavy -- bash -c 'echo "${MOTHER_HEAVY_STATUS_FILE-unset}"'
    [ "$status" -eq 0 ]
    [ "$output" = "unset" ]
}

@test "a zero poll interval falls back to the default instead of spinning" {
    # Same shim as the bounded-poll test: count the waiter's own `sleep` calls. MOTHER_HEAVY_POLL_S=0
    # would make a busy loop; the 2 s default sleeps about twice in a 3 s wait.
    export MOTHER_HEAVY_XCODE_LIMIT=1
    real_sleep=$(command -v sleep)
    cat > "$_MOCK_BIN/sleep" <<SH
#!/usr/bin/env bash
echo "\$PPID" >> "$MOTHER_ROOT/sleep-calls"
exec "$real_sleep" "\$@"
SH
    chmod +x "$_MOCK_BIN/sleep"
    _hold_slot xcode
    _until 5 _has_owner xcode 1
    _bg waiter env MOTHER_HEAVY_POLL_S=0 mother-heavy-slot xcode --timeout 3 -- true; w=$BGPID
    _finish "$w" 10
    [ "$RC" -eq 75 ]
    calls=$(grep -c "^${w}\$" "$MOTHER_ROOT/sleep-calls" || true)
    [ "$calls" -le 4 ]
}

# ---------------------------------------------------------------------------
# millisecond races that must not make a waiter fail open (deterministic: a PATH shim pauses exactly
# the racing command, bounded at 10 s, then lets it proceed so nothing can hang)

@test "a reclaim that succeeds is not mistaken for an unremovable slot when a newcomer takes the freed slot at once" {
    # Waiter A reclaims a dead holder's slot-1. The shim holds A inside the window after the slot dir is
    # gone and before the reclaim mutex is dropped; newcomer B takes the freed slot-1 in that window.
    # A's reclaim worked, so A must queue behind B, not conclude "cannot remove stale" and run unslotted.
    export MOTHER_HEAVY_XCODE_LIMIT=1
    _write_owner "$SLOTS/xcode/slot-1" "$(_dead_pid)" "Mon Jan  1 00:00:00 2001" xcode - "dead build"
    real_rm=$(command -v rm)
    cat > "$_MOCK_BIN/rm" <<SH
#!/usr/bin/env bash
for a in "\$@"; do
    case "\$a" in
        */.reclaim/owner)
            if [ ! -e "$MOTHER_ROOT/rm.paused" ]; then
                : > "$MOTHER_ROOT/rm.paused"
                i=0
                while [ ! -e "$SLOTS/xcode/slot-1/owner" ] && [ "\$i" -lt 200 ]; do sleep 0.05; i=\$((i + 1)); done
            fi ;;
    esac
done
exec "$real_rm" "\$@"
SH
    chmod +x "$_MOCK_BIN/rm"

    _bg a mother-heavy-slot xcode --timeout 20 -- timed a 1; pa=$BGPID
    _until 10 test -e "$MOTHER_ROOT/rm.paused"
    _bg b mother-heavy-slot xcode --timeout 20 -- timed b 1; pb=$BGPID
    _finish "$pa" 25; ra=$RC
    _finish "$pb" 25; rb=$RC
    "$real_rm" -f "$_MOCK_BIN/rm"; hash -r   # a deleted shim must not stay in bats' own PATH lookups
    [ "$ra" -eq 0 ]
    [ "$rb" -eq 0 ]
    [ -f "$TS/a.end" ] && [ -f "$TS/b.end" ]
    run grep -E 'unavailable|unslotted' "$IO/a.err" "$IO/b.err"
    echo "$output"   # shown by bats when the assertion below fails
    [ "$status" -ne 0 ]
    run grep ' unslotted ' "$LOG"
    [ "$status" -ne 0 ]
    _no_overlap a b
    grep -Eq ' reclaimed pool=xcode .*why=dead' "$LOG"
    [ "$(grep -c ' acquired pool=xcode ' "$LOG")" -eq 2 ]
}

@test "a failed mkdir whose holder releases before the check retries instead of running unslotted" {
    # Holder H has rust slot-1. Waiter W's mkdir of slot-1 fails (held); the shim then holds W until H has
    # released slot-1, so W's follow-up "does the slot dir exist?" check sees it gone. W must retry and run
    # slotted, not report "cannot create" and run unslotted next to the other holders.
    export MOTHER_HEAVY_RUST_LIMIT=2
    _bg h mother-heavy-slot rust -- hold 30 "$MOTHER_ROOT/hold.pid"; ph=$BGPID
    _until 5 _has_owner rust 1
    _until 5 test -s "$MOTHER_ROOT/hold.pid"
    real_mkdir=$(command -v mkdir) real_rm=$(command -v rm)
    cat > "$_MOCK_BIN/mkdir" <<SH
#!/usr/bin/env bash
"$real_mkdir" "\$@"
rc=\$?
if [ "\$rc" -ne 0 ]; then
    for a in "\$@"; do
        case "\$a" in
            */rust/slot-1)
                if [ ! -e "$MOTHER_ROOT/mkdir.once" ]; then
                    : > "$MOTHER_ROOT/mkdir.once"
                    : > "$MOTHER_ROOT/mkdir.paused"
                    i=0
                    while [ -d "\$a" ] && [ "\$i" -lt 200 ]; do sleep 0.05; i=\$((i + 1)); done
                fi ;;
        esac
    done
fi
exit "\$rc"
SH
    chmod +x "$_MOCK_BIN/mkdir"

    _bg w mother-heavy-slot rust --timeout 20 -- bash -c 'cat "$1"/slot-*/owner 2>/dev/null; true' _ "$SLOTS/rust"; pw=$BGPID
    _until 10 test -e "$MOTHER_ROOT/mkdir.paused"
    kill "$(cat "$MOTHER_ROOT/hold.pid")"    # exact pid: ends H's command, H then releases slot-1
    _finish "$pw" 25; rw=$RC
    "$real_rm" -f "$_MOCK_BIN/mkdir"; hash -r
    [ "$rw" -eq 0 ]
    run grep -E 'unavailable|unslotted' "$IO/w.err"
    echo "$output"   # shown by bats when the assertion below fails
    [ "$status" -ne 0 ]
    run grep ' unslotted ' "$LOG"
    [ "$status" -ne 0 ]
    # W's command ran while holding a slot: one of the owner lines it printed is W's own.
    [ -n "$(awk -F'\t' -v p="$pw" '$1 == p { print $1 }' "$IO/w.out")" ]
    grep -Eq " acquired pool=rust class=rust pid=$pw " "$LOG"
    _finish "$ph" 10
}

@test "HUP to the helper is forwarded to the command and its descendants, releases the slot and exits 129" {
    export MOTHER_HEAVY_XCODE_LIMIT=1 MARKER="$MOTHER_ROOT/marker" READY="$MOTHER_ROOT/ready" \
           ARGFILE="$MOTHER_ROOT/arg" GCFILE="$MOTHER_ROOT/gc"
    cat > "$_MOCK_BIN/hupchild" <<'SH'
#!/usr/bin/env bash
echo $$ >> "$MOTHER_ROOT/pids"
printf '%s' "$1" > "$ARGFILE"
trap 'echo HUP >> "$MARKER"; exit 0' HUP
sleep 30 &
echo $! > "$GCFILE"
echo $! >> "$MOTHER_ROOT/pids"
echo ready > "$READY"
wait
SH
    chmod +x "$_MOCK_BIN/hupchild"
    spaced="build all  targets --flag='x y'"
    _bg h mother-heavy-slot xcode -- hupchild "$spaced"; h=$BGPID
    _until 5 test -f "$READY"
    _has_owner xcode 1
    gc=$(cat "$GCFILE")
    kill -HUP "$h"
    _finish "$h" 15
    [ "$RC" -eq 129 ]
    grep -q HUP "$MARKER"
    [ "$(cat "$ARGFILE")" = "$spaced" ]
    run _alive "$gc"
    [ "$status" -ne 0 ]
    [ ! -d "$SLOTS/xcode/slot-1" ]
}

@test "two racing mkdirs that both report success (uutils coreutils) still give the slot to one helper" {
    # uutils `mkdir` (GitHub's ubuntu-latest) tells BOTH of two racing callers it created the dir. The shim
    # reproduces that on any platform: the first two `mkdir .../xcode/slot-1` calls wait for each other
    # (bounded, 10 s), then both "succeed" (mkdir -p). The O_EXCL owner create must still pick one winner.
    export MOTHER_HEAVY_XCODE_LIMIT=1
    mkdir -p "$SLOTS/xcode"
    real_mkdir=$(command -v mkdir)
    cat > "$_MOCK_BIN/mkdir" <<SH
#!/usr/bin/env bash
for a in "\$@"; do
    case "\$a" in
        */xcode/slot-1)
            n=\$(ls "$MOTHER_ROOT"/mkdir.arrived.* 2>/dev/null | wc -l | tr -d ' ')
            if [ "\$n" -lt 2 ]; then
                : > "$MOTHER_ROOT/mkdir.arrived.\$\$"
                i=0
                while [ "\$(ls "$MOTHER_ROOT"/mkdir.arrived.* 2>/dev/null | wc -l | tr -d ' ')" -lt 2 ] && [ "\$i" -lt 200 ]; do
                    sleep 0.05; i=\$((i + 1))
                done
                exec "$real_mkdir" -p "\$a"
            fi ;;
    esac
done
exec "$real_mkdir" "\$@"
SH
    chmod +x "$_MOCK_BIN/mkdir"

    _bg a mother-heavy-slot xcode --timeout 20 -- timed a 1; pa=$BGPID
    _until 10 eval 'ls "$MOTHER_ROOT"/mkdir.arrived.* >/dev/null 2>&1'
    _bg b mother-heavy-slot xcode --timeout 20 -- timed b 1; pb=$BGPID
    _finish "$pa" 25; ra=$RC
    _finish "$pb" 25; rb=$RC
    command rm -f "$_MOCK_BIN/mkdir"
    [ "$(ls "$MOTHER_ROOT"/mkdir.arrived.* | wc -l | tr -d ' ')" -eq 2 ]   # the race really happened
    [ "$ra" -eq 0 ]
    [ "$rb" -eq 0 ]
    run grep -E 'unavailable|unslotted' "$IO/a.err" "$IO/b.err"
    echo "$output"
    [ "$status" -ne 0 ]
    _no_overlap a b
    [ "$(grep -c ' acquired pool=xcode ' "$LOG")" -eq 2 ]
}

@test "an ownerless slot above a lowered limit is reclaimed after the grace period" {
    export MOTHER_HEAVY_RUST_LIMIT=1 MOTHER_HEAVY_OWNERLESS_GRACE_S=2
    mkdir -p "$SLOTS/rust/slot-2"   # left by a SIGKILL between removing the owner and the rmdir; limit was 2
    # Within the grace period the stray dir still counts against the lowered limit (pool full).
    run --separate-stderr mother-heavy-slot rust --timeout 1 -- echo ran
    [ "$status" -eq 75 ]
    [ -d "$SLOTS/rust/slot-2" ]
    run --separate-stderr mother-heavy-slot rust --timeout 6 -- echo ran
    [ "$status" -eq 0 ]
    [ "$output" = "ran" ]
    [ ! -d "$SLOTS/rust/slot-2" ]
    grep -Eq ' reclaimed pool=rust .*slot=slot-2 why=ownerless' "$LOG"
}

@test "an ownerless slot above the limit stops blocking the pool once reclaimed" {
    export MOTHER_HEAVY_RUST_LIMIT=1 MOTHER_HEAVY_OWNERLESS_GRACE_S=1
    mkdir -p "$SLOTS/rust/slot-2"
    _hold_slot rust
    _until 5 _has_owner rust 1
    run --separate-stderr mother-heavy-slot rust --timeout 4 -- echo ran
    [ "$status" -eq 75 ]            # slot-1 is live; slot-2 must not have been stolen as a free slot
    [ ! -d "$SLOTS/rust/slot-2" ]
    grep -Eq 'reclaimed pool=rust .*slot=slot-2 why=ownerless' "$LOG"
}

@test "heavy prune removes an empty ownerless slot dir older than the grace period; doctor shows it stale" {
    export MOTHER_HEAVY_RUST_LIMIT=1 MOTHER_HEAVY_OWNERLESS_GRACE_S=60
    mkdir -p "$SLOTS/rust/slot-2"
    run mother heavy prune
    [ -d "$SLOTS/rust/slot-2" ]     # fresh: may still be being created
    run mother doctor
    [[ "$output" != *"stale: rust slot 2"* ]]
    touch -t 200001010000 "$SLOTS/rust/slot-2"
    run mother doctor
    [[ "$output" == *"stale: rust slot 2"*"fix: mother heavy prune"* ]]
    run mother heavy prune
    [ "$status" -eq 0 ]
    [[ "$output" == *"removed stale slot rust/slot-2 (no owner)"* ]]
    [ ! -d "$SLOTS/rust/slot-2" ]
}

@test "the helper exits and releases its slot when the process that started it is killed" {
    export MOTHER_HEAVY_RUST_LIMIT=1 MOTHER_HEAVY_PARENT_POLL_S=0.5
    : > "$MOTHER_ROOT/pids"
    _bg parent bash -c 'mother-heavy-slot rust -- hold 30 & wait'
    parent=$BGPID
    _until 5 _has_owner rust 1
    helper=$(cut -f1 "$SLOTS/rust/slot-1/owner")
    _until 5 test -s "$MOTHER_ROOT/pids"
    sleeper=$(head -1 "$MOTHER_ROOT/pids")
    _alive "$helper"
    _alive "$sleeper"
    kill -9 "$parent"               # what a killed Bash tool call looks like to the helper
    _until 10 sh -c "! kill -0 $helper 2>/dev/null"
    ! _alive "$helper"
    ! _alive "$sleeper"             # the command's tree went with it
    [ ! -d "$SLOTS/rust/slot-1" ]   # released, not left for a stale reclaim
}

@test "a ps that returns nothing does not make the parent watcher kill the command" {
    export MOTHER_HEAVY_RUST_LIMIT=1 MOTHER_HEAVY_PARENT_POLL_S=0.2
    printf '#!/bin/sh\nexit 1\n' > "$_MOCK_BIN/ps"; chmod +x "$_MOCK_BIN/ps"
    run mother-heavy-slot rust -- sh -c 'sleep 2; echo finished'
    [ "$status" -eq 0 ]
    [[ "$output" == *finished* ]]
}

@test "MOTHER_HEAVY_PARENT_POLL_S of 0 or junk falls back instead of spinning" {
    export MOTHER_HEAVY_RUST_LIMIT=1
    printf '#!/bin/sh\necho x >> "%s/ps.calls"\nexit 1\n' "$MOTHER_ROOT" > "$_MOCK_BIN/ps"; chmod +x "$_MOCK_BIN/ps"
    for v in 0 abc; do
        rm -f "$MOTHER_ROOT/ps.calls"
        MOTHER_HEAVY_PARENT_POLL_S=$v run mother-heavy-slot rust -- sleep 1
        [ "$status" -eq 0 ]
        # default poll is 2 s: a 1 s command sees no watcher pass; a spinning loop would call ps many times
        [ "$(wc -l < "$MOTHER_ROOT/ps.calls" 2>/dev/null || echo 0)" -le 2 ]
    done
}

@test "a waiting helper whose parent is killed gives up its ticket and exits" {
    export MOTHER_HEAVY_RUST_LIMIT=1 MOTHER_HEAVY_PARENT_POLL_S=0.5
    _hold_slot rust
    _until 5 _has_owner rust 1
    _bg parent bash -c 'mother-heavy-slot rust -- echo ran & echo $! > "$MOTHER_ROOT/waiter.pid"; wait'
    parent=$BGPID
    _until 5 _has_ticket rust
    waiter=$(cat "$MOTHER_ROOT/waiter.pid")
    kill -9 "$parent"
    _until 10 sh -c "! kill -0 $waiter 2>/dev/null"
    ! _alive "$waiter"
    ! _has_ticket rust
    _alive "$HOLDER"                # the live holder is untouched
}

@test "a malformed waiter ticket past the grace period is pruned, a fresh one is left" {
    export MOTHER_HEAVY_RUST_LIMIT=1 MOTHER_HEAVY_OWNERLESS_GRACE_S=60
    mkdir -p "$SLOTS/rust/waiters"
    : > "$SLOTS/rust/waiters/0000000001-$$"
    run mother heavy prune
    [ -f "$SLOTS/rust/waiters/0000000001-$$" ]
    touch -t 200001010000 "$SLOTS/rust/waiters/0000000001-$$"
    run mother heavy prune
    [ ! -f "$SLOTS/rust/waiters/0000000001-$$" ]
}
