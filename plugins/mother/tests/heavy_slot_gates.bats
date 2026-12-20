#!/usr/bin/env bats
# heavy_slot_gates.bats — quality gates take heavy-work slots (lib/gates.sh).
#
# A local gate whose command is an Xcode/Swift build, a cargo build, or a
# configured heavy `make` target runs inside `mother-heavy-slot ... --note
# "gate <name>"`. Anything else is not wrapped. A slot wait that times out makes
# the gate `unavailable` (reason heavy_slot_timeout), never `failed`.
#
# Harness copied from gates_runner.bats: temp git repo with a bare origin,
# resolved crew JSON, mother_gates_run driven through `bash -c`. Background
# processes are recorded in $PIDS and ended by exact pid in teardown.

bats_require_minimum_version 1.5.0
load 'test_helper'

setup() {
    setup_mother_env
    unset MOTHER_GATES_ENABLED MOTHER_PHI_REPOS MOTHER_JOB_ID \
          MOTHER_HEAVY_XCODE_LIMIT MOTHER_HEAVY_RUST_LIMIT MOTHER_HEAVY_HEAVY_LIMIT \
          MOTHER_HEAVY_MAX_WAIT_S MOTHER_HEAVY_HELD MOTHER_HEAVY_STATUS_FILE \
          MOTHER_HEAVY_GATES MOTHER_HEAVY_GATE_MAKE_TARGETS MOTHER_HEAVY_GATE_MAX_WAIT_S
    export MOTHER_POSTURE_ENABLED=0
    export MOTHER_HEAVY_POLL_S=0.2
    # Safety net: no gate should ever wait unboundedly if the implementation misbehaves.
    export MOTHER_HEAVY_GATE_MAX_WAIT_S=60

    ORIGIN="$MOTHER_ROOT/origin.git"
    REPO="$MOTHER_ROOT/work/gaterepo"
    OUT="$MOTHER_ROOT/out"            # outside the work tree on purpose
    CREW="$MOTHER_ROOT/crew.json"
    SLOTS="$RUNNER_DIR/heavy-slots"
    LOG="$SLOTS/log"
    PIDS="$MOTHER_ROOT/pids"
    TS="$MOTHER_ROOT/ts"
    mkdir -p "$REPO" "$OUT" "$TS"
    : > "$PIDS"
    git init -q --bare "$ORIGIN"
    (
        cd "$REPO"
        git init -q
        git symbolic-ref HEAD refs/heads/main
        git config user.email "test@example.com"
        git config user.name "Test"
        echo "# repo" > README.md
        git add .
        git commit -q -m "init"
        git remote add origin "$ORIGIN"
        git push -q -u origin main
        git checkout -q -b feature/x
        mkdir -p app
        echo '<?php' > app/Foo.php
        git add .
        git commit -q -m "feature work"
        git push -q -u origin feature/x
    ) >/dev/null 2>&1

    # fake xcodebuild: records start/end (fractional epoch) per invocation, takes ~1s.
    cat > "$_MOCK_BIN/xcodebuild" <<'SH'
#!/usr/bin/env bash
python3 -c 'import time;print(time.time())' > "$MOTHER_ROOT/ts/xc.$$.start"
sleep 1
python3 -c 'import time;print(time.time())' > "$MOTHER_ROOT/ts/xc.$$.end"
SH
    printf '#!/usr/bin/env bash\nexit 0\n' > "$_MOCK_BIN/cargo"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$_MOCK_BIN/make"
    cat > "$_MOCK_BIN/hold" <<'SH'
#!/usr/bin/env bash
echo $$ >> "$MOTHER_ROOT/pids"
exec sleep "${1:-30}"
SH
    chmod +x "$_MOCK_BIN/xcodebuild" "$_MOCK_BIN/cargo" "$_MOCK_BIN/make" "$_MOCK_BIN/hold"
}

teardown() {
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

_check() { # name run [extra-jq-object]
    jq -nc --arg name "$1" --arg run "$2" --argjson extra "${3:-{\}}" '
        {name: $name, run: $run, when: null, blocking: true, where: "any",
         timeout_s: 30, hint: null} + $extra'
}

_write_crew() {
    local checks
    checks=$(printf '%s\n' "$@" | jq -sc '.')
    jq -n --argjson checks "$checks" '{
        version: 1, source_ref: "origin/main", source_sha: "abc", phi_sensitive: false,
        gates: {mode: "observe", max_attempts: 3, budget_minutes: 15, checks: $checks},
        lenses: null}' > "$CREW"
}

_gates() {
    run --separate-stderr bash -c '
        set -u
        source "$1/gates.sh"
        shift
        mother_gates_run "$@"' _ "$_LIB_DIR" "$REPO" "$CREW" origin/main "$OUT" --allow-unpushed
}

# _gates_bg <out-subdir> <result-file> — a gate run in the background; pid in $BGPID.
_gates_bg() {
    bash -c '
        set -u
        source "$1/gates.sh"
        shift
        mother_gates_run "$@"' _ "$_LIB_DIR" "$REPO" "$CREW" origin/main "$OUT/$1" --allow-unpushed \
        >"$2" 2>/dev/null 3>&- </dev/null &
    BGPID=$!
    echo "$BGPID" >> "$PIDS"
}

_res() { printf '%s' "$output" | jq -r --arg n "$1" '.results[] | select(.name == $n) | .'"$2"; }
_status() { printf '%s' "$output" | jq -r '.status'; }

_alive() {
    kill -0 "$1" 2>/dev/null || return 1
    local s
    s=$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')
    [ -n "$s" ] && [ "${s#Z}" = "$s" ]
}

_until() {
    local n=$(( $1 * 10 )) i=0
    shift
    until "$@"; do
        i=$((i + 1))
        [ "$i" -le "$n" ] || return 1
        sleep 0.1
    done
}

_has_owner() { [ -s "$SLOTS/$1/slot-$2/owner" ]; }

_log_has() { [ -f "$LOG" ] && grep -Eq "$1" "$LOG"; }

# ---------------------------------------------------------------------------

@test "two concurrent xcodebuild gates never overlap when the xcode limit is 1, and both pass" {
    export MOTHER_HEAVY_XCODE_LIMIT=1
    _write_crew "$(_check xc 'xcodebuild -version')"
    _gates_bg a "$MOTHER_ROOT/a.json"; pa=$BGPID
    _gates_bg b "$MOTHER_ROOT/b.json"; pb=$BGPID
    wait "$pa"; wait "$pb"
    [ "$(jq -r '.status' "$MOTHER_ROOT/a.json")" = "passed" ]
    [ "$(jq -r '.status' "$MOTHER_ROOT/b.json")" = "passed" ]
    [ "$(ls "$TS"/xc.*.start | wc -l | tr -d ' ')" -eq 2 ]
    ls "$TS"
    python3 -c '
import glob, sys
iv = sorted((float(open(f).read()), float(open(f[:-6] + ".end").read())) for f in glob.glob(sys.argv[1] + "/xc.*.start"))
sys.exit(0 if iv[0][1] <= iv[1][0] else 1)' "$TS"
    # the slot is released and the gate label is recorded
    [ -z "$(find "$SLOTS" -name 'slot-*' 2>/dev/null)" ]
    grep -Fq 'label=gate xc' "$LOG"
}

@test "a gate that is not a heavy command takes no slot, no ticket and writes no log line" {
    _write_crew "$(_check plain 'true')"
    _gates
    [ "$status" -eq 0 ]
    [ "$(_status)" = "passed" ]
    [ -z "$(find "$SLOTS" -path '*waiters/*' -type f 2>/dev/null)" ]
    if [ -f "$LOG" ]; then [ ! -s "$LOG" ]; fi
}

@test "MOTHER_HEAVY_GATES=0 disables wrapping" {
    export MOTHER_HEAVY_GATES=0
    _write_crew "$(_check xc 'xcodebuild -version')"
    _gates
    [ "$(_status)" = "passed" ]
    ! _log_has ' acquired '
}

@test "a slot wait that times out leaves the gate unavailable (heavy_slot_timeout), never failed" {
    export MOTHER_HEAVY_XCODE_LIMIT=1 MOTHER_HEAVY_GATE_MAX_WAIT_S=1
    mother-heavy-slot xcode -- hold 30 >/dev/null 2>&1 3>&- </dev/null &
    echo $! >> "$PIDS"
    _until 5 _has_owner xcode 1
    _write_crew "$(_check xc 'xcodebuild -version')"
    _gates
    [ "$status" -eq 0 ]
    [ "$(_res xc result)" = "unavailable" ]
    [ "$(_res xc unavailable_reason)" = "heavy_slot_timeout" ]
    [ "$(_status)" = "incomplete" ]
    [ "$(printf '%s' "$output" | jq -c '.not_run')" = '["xc"]' ]
    # the build itself never ran
    [ -z "$(ls "$TS" 2>/dev/null)" ]
}

@test "a cargo gate is classed rust" {
    _write_crew "$(_check clippy 'cargo +nightly clippy --all-targets')"
    _gates
    [ "$(_status)" = "passed" ]
    _log_has ' acquired pool=rust '
    grep -Fq 'label=gate clippy' "$LOG"
}

@test "a make target listed in MOTHER_HEAVY_GATE_MAKE_TARGETS is classed heavy; other make targets are not wrapped" {
    export MOTHER_HEAVY_GATE_MAKE_TARGETS="ios-test"
    _write_crew "$(_check ios 'make ios-test')" "$(_check ci 'make ci-remote')"
    _gates
    [ "$(_status)" = "passed" ]
    _log_has ' acquired pool=heavy '
    grep -Fq 'label=gate ios' "$LOG"
    ! grep -Fq 'label=gate ci' "$LOG"
}

@test "the gate slot wait stays well below the check's timeout" {
    run env -u MOTHER_HEAVY_GATE_MAX_WAIT_S bash -c 'set -u; source "$1/gates.sh"
        MOTHER_HEAVY_GATE_MAX_WAIT_S=100 _gates_heavy_wait 30
        _gates_heavy_wait 900
        MOTHER_HEAVY_GATE_MAX_WAIT_S=5000 _gates_heavy_wait 3000
        _gates_heavy_wait 8' _ "$_LIB_DIR"
    [ "$status" -eq 0 ]
    [ "$output" = $'20\n450\n2700\n0' ]
}

@test "a gate that waited for a slot keeps its full command budget: waited, then slow is not recorded failed" {
    export MOTHER_HEAVY_RUST_LIMIT=1 MOTHER_HEAVY_GATE_MAX_WAIT_S=3
    printf '#!/usr/bin/env bash\nsleep 11\n' > "$_MOCK_BIN/cargo"
    mother-heavy-slot rust -- hold 2 >/dev/null 2>&1 3>&- </dev/null &
    echo $! >> "$PIDS"
    _until 5 _has_owner rust 1
    # timeout_s 13: the slot wait (about 2 s) plus an 11 s build exceeds 13 s, but is within the budget the
    # command has once it holds a slot.
    _write_crew "$(_check build 'cargo build' '{"timeout_s": 13}')"
    _gates
    [ "$status" -eq 0 ]
    _log_has ' acquired pool=rust .*waited=[1-9]'
    [ "$(_res build result)" = "passed" ]
}
