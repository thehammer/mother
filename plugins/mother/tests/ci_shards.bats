#!/usr/bin/env bats
# ci_shards.bats — behaviour of scripts/test-shards.sh and scripts/run-tests.sh
# (CI sharding, quarantine retry, strict skips, Go half).
#
# Everything runs against fixtures in a per-test temp dir (under MOTHER_ROOT)
# via MOTHER_TESTS_DIR / MOTHER_BROKER_DIR / MOTHER_TEST_OUT and a stub `go` /
# `gofmt` on PATH. Never starts the broker. A few tests read the REAL tests dir
# (list/pick/check only; nothing is run) and the REAL workflow file (read as text).
#
# Sections 12+ cover the worker-mode shards of the PR checks and the `ci-ok`
# verdict. A silent pass is the risk there, so every rejecting test first shows
# that the unbroken fixture is accepted. Multi-assertion tests use helpers and
# `[ ]` (bash 3.2 does not fail a test on a mid-test `[[ ]]` or `!`).

load 'test_helper'

setup() {
    setup_mother_env
    # The suite may itself run in GitHub Actions; nested runs must never write
    # into the real step summary.
    unset GITHUB_STEP_SUMMARY GITHUB_ACTIONS
    # A nested bats that inherits BATS_TEST_TIMEOUT hangs until the countdown fires whenever a nested test
    # fails (CI doesn't set it; a developer might), so the fixture runs never get it.
    unset BATS_TEST_TIMEOUT

    SCRIPTS="$_PLUGIN_DIR/scripts"
    TS="$SCRIPTS/test-shards.sh"
    RT="$SCRIPTS/run-tests.sh"

    FX="$MOTHER_ROOT/fx"
    export MOTHER_TESTS_DIR="$FX/tests"
    export MOTHER_BROKER_DIR="$FX/broker"
    export MOTHER_TEST_OUT="$FX/out"
    mkdir -p "$MOTHER_TESTS_DIR" "$MOTHER_BROKER_DIR"
    unset MOTHER_TEST_STRICT_SKIPS MOTHER_TEST_LANES
    # The PR checks export these; the fixtures set their own.
    unset MOTHER_TEST_DISPATCH_MODE SHARDS WORKER_SHARDS NEEDS_JSON

    export STUB_GO_LOG="$FX/go.log"
    export MARKER_DIR="$FX/markers"
    mkdir -p "$MARKER_DIR"
    unset STUB_GO_FAIL_TEST STUB_GO_FAIL_BUILD STUB_GO_FAIL_VET STUB_GO_RUN_FAIL STUB_GOFMT_OUT
    make_stub_go
}

teardown() {
    teardown_mother_env
}

# ---------------------------------------------------------------- helpers

TAB="$(printf '\t')"

# Stub go + gofmt first on PATH. Logs one line per call:
#   go GOOS=<value> <argv...>      /      gofmt <argv...>
make_stub_go() {
    local d="$FX/stubs"
    mkdir -p "$d"
    cat > "$d/go" <<'EOF'
#!/usr/bin/env bash
echo "go GOOS=${GOOS:-} $*" >> "${STUB_GO_LOG:?}"
case "${1:-}" in
    build)
        if [ -n "${STUB_GO_FAIL_BUILD:-}" ]; then echo "stub go: build failed" >&2; exit 1; fi
        prev=""
        for a in "$@"; do
            if [ "$prev" = "-o" ]; then
                mkdir -p "$(dirname "$a")"; : > "$a"; chmod +x "$a"
            fi
            prev="$a"
        done
        exit 0 ;;
    vet)
        if [ -n "${STUB_GO_FAIL_VET:-}" ]; then echo "stub go: vet failed" >&2; exit 1; fi
        exit 0 ;;
    test)
        case " $* " in
            *" -run "*)
                if [ -n "${STUB_GO_RUN_FAIL:-}" ]; then echo "stub go: quarantined test failed" >&2; exit 1; fi
                exit 0 ;;
        esac
        if [ -n "${STUB_GO_FAIL_TEST:-}" ]; then echo "stub go: test failed" >&2; exit 1; fi
        exit 0 ;;
esac
exit 0
EOF
    cat > "$d/gofmt" <<'EOF'
#!/usr/bin/env bash
echo "gofmt $*" >> "${STUB_GO_LOG:?}"
[ -n "${STUB_GOFMT_OUT:-}" ] && echo "$STUB_GOFMT_OUT"
exit 0
EOF
    chmod +x "$d/go" "$d/gofmt"
    export PATH="$d:$PATH"
}

# mk_bats <name.bats> : a one-test passing file in the tests dir.
mk_bats() {
    printf '@test "ok" {\n  true\n}\n' > "$MOTHER_TESTS_DIR/$1"
}

# mk_marker_bats <name.bats> : passing file that records each time it runs.
mk_marker_bats() {
    cat > "$MOTHER_TESTS_DIR/$1" <<'EOF'
@test "mark" {
  echo ran >> "$MARKER_DIR/$(basename "$BATS_TEST_FILENAME")"
}
EOF
}

mk_failing_bats() {
    printf '@test "boom" {\n  false\n}\n' > "$MOTHER_TESTS_DIR/$1"
}

# make_fixture : 12 files with assorted weights.
make_fixture() {
    local i w ws="9 1 14 3 3 27 5 8 2 11 6 40"
    i=0
    : > "$MOTHER_TESTS_DIR/shard-weights.tsv"
    echo "# fixture weights" >> "$MOTHER_TESTS_DIR/shard-weights.tsv"
    for w in $ws; do
        i=$((i + 1))
        mk_bats "$(printf 'f%02d.bats' "$i")"
        printf 'f%02d.bats\t%s\n' "$i" "$w" >> "$MOTHER_TESTS_DIR/shard-weights.tsv"
    done
}

# lines_in <file> : line count, 0 when missing.
lines_in() {
    if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi
}

# union_of_picks <M> : every file from pick 1..M (sorted).
union_of_picks() {
    local m="$1" n
    n=1
    while [ "$n" -le "$m" ]; do
        "$TS" pick "$n" "$m" || return 1
        n=$((n + 1))
    done
}

assert_partition() {
    local m="$1" expected got dups
    expected="$("$TS" linux)"
    got="$(union_of_picks "$m" | sort)"
    dups="$(union_of_picks "$m" | sort | uniq -d)"
    [ -z "$dups" ] || { echo "duplicates for M=$m: $dups"; return 1; }
    [ "$got" = "$(echo "$expected" | sort)" ] || { echo "M=$m union != list"; echo "$got"; return 1; }
}

# ---------------------------------------------------- 1. partition

@test "every file lands in exactly one shard for M=1, 5 and 8 (fixture)" {
    make_fixture
    assert_partition 1
    assert_partition 5
    assert_partition 8
}

@test "every real tests-dir file lands in exactly one shard for M=1, 5 and 8" {
    unset MOTHER_TESTS_DIR MOTHER_BROKER_DIR
    assert_partition 1
    assert_partition 5
    assert_partition 8
    # list matches the actual top-level bats files
    expected="$(cd "$_PLUGIN_DIR/tests" && ls -1 ./*.bats | sed 's|^\./||' | LC_ALL=C sort)"
    [ "$("$TS" list)" = "$expected" ]
    # ...and every one of them is in the Linux set or the macOS set, never both
    [ "$( { "$TS" linux; "$TS" macos; } | LC_ALL=C sort)" = "$expected" ]
    [ -z "$( { "$TS" linux; "$TS" macos; } | LC_ALL=C sort | uniq -d)" ]
}

# --------------------------------------------- 1b. macOS-only tag

@test "a file tagged '# requires: macos' is in the macOS set and in no Linux shard" {
    mk_bats a.bats; mk_bats b.bats; mk_bats c.bats
    sed -i.bak '1a\
# requires: macos - needs plutil
' "$MOTHER_TESTS_DIR/b.bats"
    run "$TS" macos
    [ "$output" = "b.bats" ]
    run "$TS" linux
    [ "$output" = "$(printf 'a.bats\nc.bats')" ]
    [ -z "$( { "$TS" pick 1 2; "$TS" pick 2 2; } | grep -x b.bats)" ]
    [ "$("$TS" list | wc -l | tr -d ' ')" = "3" ]
    run "$TS" check 2
    [ "$status" -eq 0 ]
}

@test "the macOS marker is only read from the first 10 lines and must be an exact marker" {
    mk_bats a.bats; mk_bats b.bats
    { for _i in 1 2 3 4 5 6 7 8 9 10; do echo "# filler"; done; echo "# requires: macos"; } >> "$MOTHER_TESTS_DIR/a.bats"
    echo "# requires: macosx" >> "$MOTHER_TESTS_DIR/b.bats"
    run "$TS" macos
    [ -z "$output" ]
}

@test "list prints sorted basenames of top-level bats files only" {
    mk_bats b.bats; mk_bats a.bats; mk_bats c.bats
    mkdir -p "$MOTHER_TESTS_DIR/helpers"
    echo hi > "$MOTHER_TESTS_DIR/notes.txt"
    run "$TS" list
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'a.bats\nb.bats\nc.bats')" ]
}

# ------------------------------------------------ 2. determinism / LPT

@test "assign and pick are deterministic across calls" {
    make_fixture
    a1="$("$TS" assign 5)"; a2="$("$TS" assign 5)"
    [ "$a1" = "$a2" ]
    p1="$("$TS" pick 2 5)"; p2="$("$TS" pick 2 5)"
    [ "$p1" = "$p2" ]
}

@test "assign uses greedy LPT: weights 10,9,8,3,3,2 on 3 shards" {
    for f in a b c d e f; do mk_bats "$f.bats"; done
    printf '# w\na.bats\t10\nb.bats\t9\nc.bats\t8\nd.bats\t3\ne.bats\t3\nf.bats\t2\n' \
        > "$MOTHER_TESTS_DIR/shard-weights.tsv"
    run "$TS" assign 3
    [ "$status" -eq 0 ]
    got="$(echo "$output" | cut -f1,2 | sort)"
    want="$(printf '1\ta.bats\n1\tf.bats\n2\tb.bats\n2\te.bats\n3\tc.bats\n3\td.bats' | sort)"
    [ "$got" = "$want" ]
}

@test "pick returns a shard's files heaviest first" {
    for f in a b c d e f; do mk_bats "$f.bats"; done
    printf 'a.bats\t10\nb.bats\t9\nc.bats\t8\nd.bats\t3\ne.bats\t3\nf.bats\t2\n' \
        > "$MOTHER_TESTS_DIR/shard-weights.tsv"
    run "$TS" pick 1 3
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'a.bats\nf.bats')" ]
    run "$TS" pick 3 3
    [ "$output" = "$(printf 'c.bats\nd.bats')" ]
}

@test "pick rejects out-of-range or non-integer shard numbers" {
    make_fixture
    run "$TS" pick 0 5; [ "$status" -ne 0 ]
    run "$TS" pick 6 5; [ "$status" -ne 0 ]
    run "$TS" pick x 5; [ "$status" -ne 0 ]
    run "$TS" pick 1 y; [ "$status" -ne 0 ]
}

# ------------------------------------------------ 3. unweighted files

@test "a file with no weight is still assigned exactly once, at the median weight" {
    for f in a b c z; do mk_bats "$f.bats"; done
    printf 'a.bats\t10\nb.bats\t2\nc.bats\t4\n' > "$MOTHER_TESTS_DIR/shard-weights.tsv"
    run "$TS" assign 3
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | cut -f2 | grep -c '^z.bats$')" -eq 1 ]
    [ "$(echo "$output" | awk -F'\t' '$2=="z.bats"{print $3}')" = "4" ]
    assert_partition 3
}

@test "a missing shard-weights.tsv still assigns every file once" {
    mk_bats a.bats; mk_bats b.bats; mk_bats c.bats
    assert_partition 2
}

# ---------------------------------------------------------- 4. check

@test "check passes on a clean fixture and prints the matrix JSON on stdout" {
    make_fixture
    out="$("$TS" check 5 2>/dev/null)"
    [ "$out" = "[1,2,3,4,5]" ]
}

@test "check prints a per-shard weight table on stderr" {
    make_fixture
    err="$("$TS" check 3 2>&1 >/dev/null)"
    [ -n "$err" ]
}

@test "check fails on a bats file in a subdirectory" {
    make_fixture
    mkdir -p "$MOTHER_TESTS_DIR/sub"
    mk_bats_in_sub() { printf '@test "x" {\n  true\n}\n' > "$MOTHER_TESTS_DIR/sub/hidden.bats"; }
    mk_bats_in_sub
    run "$TS" check 5
    [ "$status" -ne 0 ]
    [[ "$output" == *"hidden.bats"* ]]
}

@test "check fails when quarantine.tsv names a test that does not exist" {
    make_fixture
    printf 'f01.bats\tno such test\thttps://github.com/thehammer/mother/issues/12\tflaky\n' \
        > "$MOTHER_TESTS_DIR/quarantine.tsv"
    run "$TS" check 5
    [ "$status" -ne 0 ]
    [[ "$output" == *"no such test"* ]]
}

@test "check fails when quarantine.tsv names a bats file that does not exist" {
    make_fixture
    printf 'ghost.bats\tok\thttps://github.com/thehammer/mother/issues/12\t\n' \
        > "$MOTHER_TESTS_DIR/quarantine.tsv"
    run "$TS" check 5
    [ "$status" -ne 0 ]
    [[ "$output" == *"ghost.bats"* ]]
}

@test "check fails when a quarantine row has no issue URL" {
    make_fixture
    printf 'f01.bats\tok\t\tflaky\n' > "$MOTHER_TESTS_DIR/quarantine.tsv"
    run "$TS" check 5
    [ "$status" -ne 0 ]
    [[ "$output" == *"f01.bats"* ]]
}

@test "check fails when a quarantine issue URL does not match the mother issues pattern" {
    make_fixture
    printf 'f01.bats\tok\thttps://github.com/someone/else/issues/12\tflaky\n' \
        > "$MOTHER_TESTS_DIR/quarantine.tsv"
    run "$TS" check 5
    [ "$status" -ne 0 ]
    printf 'f01.bats\tok\thttps://github.com/thehammer/mother/issues/abc\tflaky\n' \
        > "$MOTHER_TESTS_DIR/quarantine.tsv"
    run "$TS" check 5
    [ "$status" -ne 0 ]
}

@test "check fails on a duplicate quarantine row" {
    make_fixture
    {
        printf 'f01.bats\tok\thttps://github.com/thehammer/mother/issues/12\tfirst\n'
        printf 'f01.bats\tok\thttps://github.com/thehammer/mother/issues/13\tsecond\n'
    } > "$MOTHER_TESTS_DIR/quarantine.tsv"
    run "$TS" check 5
    [ "$status" -ne 0 ]
    [[ "$output" == *"f01.bats"* ]]
}

@test "check accepts a valid quarantine row, comments and blank lines" {
    make_fixture
    {
        printf '# comment\n\n'
        printf 'f01.bats\tok\thttps://github.com/thehammer/mother/issues/12\t\n'
    } > "$MOTHER_TESTS_DIR/quarantine.tsv"
    run "$TS" check 5
    [ "$status" -eq 0 ]
}

@test "check fails on an allowed-skip row for a missing test" {
    make_fixture
    printf 'f01.bats\tnot a test\tneeds docker\n' > "$MOTHER_TESTS_DIR/ci-allowed-skips.tsv"
    run "$TS" check 5
    [ "$status" -ne 0 ]
    [[ "$output" == *"not a test"* ]]
}

@test "check fails on an allowed-skip row for a missing file or with an empty reason" {
    make_fixture
    printf 'ghost.bats\tok\tneeds docker\n' > "$MOTHER_TESTS_DIR/ci-allowed-skips.tsv"
    run "$TS" check 5
    [ "$status" -ne 0 ]
    printf 'f01.bats\tok\t\n' > "$MOTHER_TESTS_DIR/ci-allowed-skips.tsv"
    run "$TS" check 5
    [ "$status" -ne 0 ]
}

@test "check accepts a valid allowed-skip row" {
    make_fixture
    printf 'f01.bats\tok\tneeds docker\n' > "$MOTHER_TESTS_DIR/ci-allowed-skips.tsv"
    run "$TS" check 5
    [ "$status" -eq 0 ]
}

@test "check fails when a go quarantine row names a test not in the broker package" {
    make_fixture
    printf 'package main\n\nfunc TestReal(t *testing.T) {}\n' > "$MOTHER_BROKER_DIR/x_test.go"
    printf 'go\tTestMissing\thttps://github.com/thehammer/mother/issues/12\t\n' \
        > "$MOTHER_TESTS_DIR/quarantine.tsv"
    run "$TS" check 5
    [ "$status" -ne 0 ]
    [[ "$output" == *"TestMissing"* ]]
}

@test "check accepts a go quarantine row for an existing go test" {
    make_fixture
    printf 'package main\n\nfunc TestReal(t *testing.T) {}\n' > "$MOTHER_BROKER_DIR/x_test.go"
    printf 'go\tTestReal\thttps://github.com/thehammer/mother/issues/12\t\n' \
        > "$MOTHER_TESTS_DIR/quarantine.tsv"
    run "$TS" check 5
    [ "$status" -eq 0 ]
}

@test "check passes on the real repo tests dir with M=5" {
    unset MOTHER_TESTS_DIR MOTHER_BROKER_DIR
    out="$("$TS" check 5 2>/dev/null)"
    [ "$out" = "[1,2,3,4,5]" ]
}

# --------------------------------------------- 5. --shard validation

@test "--shard rejects malformed or out-of-range specs and runs nothing" {
    mk_marker_bats a.bats
    for spec in 0/5 6/5 x/y 3 " "; do
        run "$RT" --shard "$spec"
        [ "$status" -ne 0 ]
    done
    [ ! -s "$STUB_GO_LOG" ]
    [ ! -d "$MOTHER_TEST_OUT/tap" ]
    [ ! -f "$MARKER_DIR/a.bats" ]
}

# --------------------------------------- 6. quarantine retry (D5)

flaky_file() {
    # one quarantined flaky test (regex-special name) + one plain passing test
    cat > "$MOTHER_TESTS_DIR/flaky.bats" <<'EOF'
@test "flaky: a.b (c)" {
  echo run >> "$FLAKY_STATE"
  [ "$(wc -l < "$FLAKY_STATE" | tr -d ' ')" -ge "${FLAKY_PASS_AT:-2}" ]
}

@test "steady" {
  echo run >> "$STEADY_STATE"
}
EOF
    export FLAKY_STATE="$FX/flaky.state" STEADY_STATE="$FX/steady.state"
    : > "$FLAKY_STATE"; : > "$STEADY_STATE"
}

QURL="https://github.com/thehammer/mother/issues/321"

@test "a quarantined test that fails then passes keeps the shard green with a warning" {
    flaky_file
    printf 'flaky.bats\tflaky: a.b (c)\t%s\tflaky on CI\n' "$QURL" > "$MOTHER_TESTS_DIR/quarantine.tsv"
    run "$RT" --shard 1/1
    [ "$status" -eq 0 ]
    warn="$(echo "$output" | grep -E '^::warning' | head -1)"
    [[ "$warn" == *"flaky: a.b (c)"* ]]
    [[ "$warn" == *"$QURL"* ]]
    # exactly the first run plus one retry of that test alone
    [ "$(lines_in "$FLAKY_STATE")" -eq 2 ]
    # the retry never re-runs the rest of the file
    [ "$(lines_in "$STEADY_STATE")" -eq 1 ]
}

@test "a quarantine retry is recorded in GITHUB_STEP_SUMMARY when set" {
    flaky_file
    printf 'flaky.bats\tflaky: a.b (c)\t%s\t\n' "$QURL" > "$MOTHER_TESTS_DIR/quarantine.tsv"
    export GITHUB_STEP_SUMMARY="$FX/summary.md"
    : > "$GITHUB_STEP_SUMMARY"
    run "$RT" --shard 1/1
    [ "$status" -eq 0 ]
    grep -F "flaky: a.b (c)" "$GITHUB_STEP_SUMMARY"
    grep -F "$QURL" "$GITHUB_STEP_SUMMARY"
}

@test "the same failing test without a quarantine row is red immediately with no retry" {
    flaky_file
    run "$RT" --shard 1/1
    [ "$status" -ne 0 ]
    [ "$(lines_in "$FLAKY_STATE")" -eq 1 ]
    [[ "$output" != *"::warning"* ]]
}

@test "a quarantined test that fails twice is red" {
    flaky_file
    export FLAKY_PASS_AT=99
    printf 'flaky.bats\tflaky: a.b (c)\t%s\t\n' "$QURL" > "$MOTHER_TESTS_DIR/quarantine.tsv"
    run "$RT" --shard 1/1
    [ "$status" -ne 0 ]
    [ "$(lines_in "$FLAKY_STATE")" -eq 2 ]
}

@test "a failing non-quarantined test in a file with a quarantined one is not forgiven" {
    cat > "$MOTHER_TESTS_DIR/mixed.bats" <<'EOF'
@test "quarantined flaky" {
  echo run >> "$FLAKY_STATE"
  [ "$(wc -l < "$FLAKY_STATE" | tr -d ' ')" -ge 2 ]
}

@test "real failure" {
  echo run >> "$REAL_STATE"
  false
}
EOF
    export FLAKY_STATE="$FX/flaky.state" REAL_STATE="$FX/real.state"
    : > "$FLAKY_STATE"; : > "$REAL_STATE"
    printf 'mixed.bats\tquarantined flaky\t%s\t\n' "$QURL" > "$MOTHER_TESTS_DIR/quarantine.tsv"
    run "$RT" --shard 1/1
    [ "$status" -ne 0 ]
    [ "$(lines_in "$REAL_STATE")" -eq 1 ]
}

# ----------------------------------------------- 7. strict skips (D6)

skippy_file() {
    cat > "$MOTHER_TESTS_DIR/skippy.bats" <<'EOF'
@test "needs docker" {
  skip "no docker here"
}
EOF
}

@test "strict skips: an unlisted skip fails the shard, naming file and test" {
    skippy_file
    export MOTHER_TEST_STRICT_SKIPS=1
    run "$RT" --shard 1/1
    [ "$status" -ne 0 ]
    [[ "$output" == *"skippy.bats"* ]]
    [[ "$output" == *"needs docker"* ]]
}

@test "strict skips: a skip listed in ci-allowed-skips.tsv passes" {
    skippy_file
    printf 'skippy.bats\tneeds docker\tno docker on runners\n' > "$MOTHER_TESTS_DIR/ci-allowed-skips.tsv"
    export MOTHER_TEST_STRICT_SKIPS=1
    run "$RT" --shard 1/1
    [ "$status" -eq 0 ]
}

@test "skips are fine when strict mode is off" {
    skippy_file
    run "$RT" --shard 1/1
    [ "$status" -eq 0 ]
}

# ------------------------------------------- 8. halves and failures

@test "no-arg mode runs bats even when the Go half fails" {
    mk_marker_bats a.bats
    export STUB_GO_FAIL_TEST=1
    run "$RT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"go: FAIL"* ]]
    [[ "$output" == *"bats: PASS"* ]]
    [ -f "$MARKER_DIR/a.bats" ]
}

@test "no-arg mode reports a bats failure with the Go half green" {
    mk_failing_bats a.bats
    run "$RT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"go: PASS"* ]]
    [[ "$output" == *"bats: FAIL"* ]]
}

@test "no-arg mode passes when both halves pass and runs every file" {
    mk_marker_bats a.bats; mk_marker_bats b.bats
    run "$RT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"go: PASS"* ]]
    [[ "$output" == *"bats: PASS"* ]]
    [ -f "$MARKER_DIR/a.bats" ] && [ -f "$MARKER_DIR/b.bats" ]
}

@test "a broker build failure fails the shard" {
    mk_marker_bats a.bats
    export STUB_GO_FAIL_BUILD=1
    run "$RT" --shard 1/1
    [ "$status" -ne 0 ]
}

@test "the broker is rebuilt on every shard run" {
    mk_bats a.bats
    run "$RT" --shard 1/1
    [ "$status" -eq 0 ]
    run "$RT" --shard 1/1
    [ "$status" -eq 0 ]
    [ "$(grep -c ' build ' "$STUB_GO_LOG")" -ge 2 ]
}

@test "--shard does not run the Go half" {
    mk_bats a.bats
    run "$RT" --shard 1/1
    [ "$status" -eq 0 ]
    ! grep -q ' test ' "$STUB_GO_LOG"
    ! grep -q ' vet ' "$STUB_GO_LOG"
    ! grep -q '^gofmt' "$STUB_GO_LOG"
}

@test "--shard keeps going after a failing file and still runs the rest" {
    mk_failing_bats a.bats
    mk_marker_bats b.bats
    mk_marker_bats c.bats
    run "$RT" --shard 1/1
    [ "$status" -ne 0 ]
    [ -f "$MARKER_DIR/b.bats" ] && [ -f "$MARKER_DIR/c.bats" ]
}

# ------------------------------------------------------ --go-only

@test "--go-only runs fmt, both vets, build and test, and no bats" {
    mk_marker_bats a.bats
    run "$RT" --go-only
    [ "$status" -eq 0 ]
    grep -q '^gofmt -l' "$STUB_GO_LOG"
    grep -q '^go GOOS= vet \./\.\.\.' "$STUB_GO_LOG"
    grep -q '^go GOOS=darwin vet \./\.\.\.' "$STUB_GO_LOG"
    grep -q ' build ' "$STUB_GO_LOG"
    grep -q ' test .*-count=1' "$STUB_GO_LOG"
    [ ! -f "$MARKER_DIR/a.bats" ]
}

@test "--go-only fails on gofmt output but still runs the later steps" {
    export STUB_GOFMT_OUT="broken.go"
    run "$RT" --go-only
    [ "$status" -ne 0 ]
    grep -q ' test ' "$STUB_GO_LOG"
}

@test "--go-only fails on a vet failure but still runs build and test" {
    export STUB_GO_FAIL_VET=1
    run "$RT" --go-only
    [ "$status" -ne 0 ]
    grep -q ' build ' "$STUB_GO_LOG"
    grep -q ' test ' "$STUB_GO_LOG"
}

@test "--go-only fails when go test fails" {
    export STUB_GO_FAIL_TEST=1
    run "$RT" --go-only
    [ "$status" -ne 0 ]
}

go_quarantine_fixture() {
    printf 'package main\n\nfunc TestFlaky(t *testing.T) {}\nfunc TestOther(t *testing.T) {}\n' \
        > "$MOTHER_BROKER_DIR/x_test.go"
    printf 'go\tTestFlaky\t%s\tflaky\n' "$QURL" > "$MOTHER_TESTS_DIR/quarantine.tsv"
}

@test "quarantined go tests are excluded from the main run and run alone once when they pass" {
    go_quarantine_fixture
    run "$RT" --go-only
    [ "$status" -eq 0 ]
    grep -F -- '-skip ^(TestFlaky)$' "$STUB_GO_LOG"
    [ "$(grep -c -F -- '-run ^TestFlaky$' "$STUB_GO_LOG")" -eq 1 ]
}

@test "a quarantined go test that fails is retried once and is red when it fails again" {
    go_quarantine_fixture
    export STUB_GO_RUN_FAIL=1
    run "$RT" --go-only
    [ "$status" -ne 0 ]
    [ "$(grep -c -F -- '-run ^TestFlaky$' "$STUB_GO_LOG")" -eq 2 ]
}

# ------------------------------------- 9. timings and TAP artifacts

@test "a shard run writes one timings line per file and a TAP file per file" {
    mk_bats a.bats; mk_bats b.bats; mk_bats c.bats
    run "$RT" --shard 1/1
    [ "$status" -eq 0 ]
    [ "$(lines_in "$MOTHER_TEST_OUT/timings.tsv")" -eq 3 ]
    for f in a b c; do
        grep -q "^$f.bats$TAB[0-9]" "$MOTHER_TEST_OUT/timings.tsv"
        [ -s "$MOTHER_TEST_OUT/tap/$f.bats.tap" ]
        grep -q '^ok ' "$MOTHER_TEST_OUT/tap/$f.bats.tap"
        [[ "$output" == *"$f.bats"* ]]
    done
}

@test "shards 1/2 and 2/2 together run every file exactly once" {
    make_fixture
    for f in "$MOTHER_TESTS_DIR"/f*.bats; do mk_marker_bats "$(basename "$f")"; done
    run "$RT" --shard 1/2
    [ "$status" -eq 0 ]
    run "$RT" --shard 2/2
    [ "$status" -eq 0 ]
    for f in "$MOTHER_TESTS_DIR"/f*.bats; do
        [ "$(lines_in "$MARKER_DIR/$(basename "$f")")" -eq 1 ]
    done
}

@test "targeted mode runs only the named files, builds the broker, and skips the Go half" {
    mk_marker_bats a.bats; mk_marker_bats b.bats; mk_marker_bats c.bats
    run "$RT" "$MOTHER_TESTS_DIR/a.bats" "$MOTHER_TESTS_DIR/c.bats"
    [ "$status" -eq 0 ]
    [ -f "$MARKER_DIR/a.bats" ] && [ -f "$MARKER_DIR/c.bats" ]
    [ ! -f "$MARKER_DIR/b.bats" ]
    grep -q ' build ' "$STUB_GO_LOG"
    ! grep -q ' test ' "$STUB_GO_LOG"
    [ "$(lines_in "$MOTHER_TEST_OUT/timings.tsv")" -eq 2 ]
}

# ------------------------------------------------------- 10. lanes

@test "MOTHER_TEST_LANES=2 runs every file exactly once" {
    for f in a b c d e f; do mk_marker_bats "$f.bats"; done
    export MOTHER_TEST_LANES=2
    run "$RT" --shard 1/1
    [ "$status" -eq 0 ]
    for f in a b c d e f; do
        [ "$(lines_in "$MARKER_DIR/$f.bats")" -eq 1 ]
    done
    [ "$(lines_in "$MOTHER_TEST_OUT/timings.tsv")" -eq 6 ]
}

@test "MOTHER_TEST_LANES=2 still fails the shard when a file fails" {
    for f in a b c; do mk_marker_bats "$f.bats"; done
    mk_failing_bats d.bats
    export MOTHER_TEST_LANES=2
    run "$RT" --shard 1/1
    [ "$status" -ne 0 ]
    for f in a b c; do
        [ "$(lines_in "$MARKER_DIR/$f.bats")" -eq 1 ]
    done
}

# ------------------------------------------- 11. weights and lanes

@test "weights merges timings dirs, keeps old values for untouched files, drops vanished files" {
    mk_bats a.bats; mk_bats b.bats; mk_bats c.bats; mk_bats untouched.bats; mk_bats quick.bats
    printf '# old\na.bats\t100\nb.bats\t50\nc.bats\t9\nuntouched.bats\t33\nquick.bats\t8\ngone.bats\t4\n' \
        > "$MOTHER_TESTS_DIR/shard-weights.tsv"
    mkdir -p "$FX/t1/x" "$FX/t2/y"
    printf 'a.bats\t7\nb.bats\t3\n' > "$FX/t1/x/timings.tsv"
    printf 'c.bats\t20\nquick.bats\t0.2\n' > "$FX/t2/y/timings.tsv"
    run "$TS" weights "$FX/t1" "$FX/t2"
    [ "$status" -eq 0 ]
    data="$(grep -v '^#' "$MOTHER_TESTS_DIR/shard-weights.tsv" | grep -v '^$')"
    want="$(printf 'a.bats\t7\nb.bats\t3\nc.bats\t20\nquick.bats\t1\nuntouched.bats\t33')"
    [ "$data" = "$want" ]
    head -1 "$MOTHER_TESTS_DIR/shard-weights.tsv" | grep -q '^#'
}

@test "lanes partitions the given files exactly once using LPT" {
    for f in a b c d; do mk_bats "$f.bats"; done
    printf 'a.bats\t10\nb.bats\t9\nc.bats\t2\nd.bats\t1\n' > "$MOTHER_TESTS_DIR/shard-weights.tsv"
    run "$TS" lanes 2 a.bats b.bats c.bats d.bats
    [ "$status" -eq 0 ]
    got="$(echo "$output" | sort)"
    want="$(printf '1\ta.bats\n1\td.bats\n2\tb.bats\n2\tc.bats' | sort)"
    [ "$got" = "$want" ]
}

@test "lanes covers every file exactly once without weights" {
    for f in a b c d; do mk_bats "$f.bats"; done
    run "$TS" lanes 2 a.bats b.bats c.bats d.bats
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | cut -f2 | sort)" = "$(printf 'a.bats\nb.bats\nc.bats\nd.bats')" ]
    [ -z "$(echo "$output" | cut -f1 | grep -v '^[12]$')" ]
}

# ------------------------------------------- 12. worker-mode helpers

# mk_worker_list <name>... : the fixture's worker-mode-files.txt, with the comment header the real one has.
mk_worker_list() {
    { echo "# worker-mode lifecycle files"; printf '%s\n' "$@"; } > "$MOTHER_TESTS_DIR/worker-mode-files.txt"
}

mk_macos_bats() {
    printf '# requires: macos - needs plutil\n@test "ok" {\n  true\n}\n' > "$MOTHER_TESTS_DIR/$1"
}

# mk_mode_bats <name.bats> : records the dispatch mode the test ran under, once per run.
mk_mode_bats() {
    printf '%s\n' \
        '@test "mode" {' \
        '  echo "${MOTHER_TEST_DISPATCH_MODE:-unset}" >> "$MARKER_DIR/$(basename "$BATS_TEST_FILENAME")"' \
        '}' > "$MOTHER_TESTS_DIR/$1"
}

# assert_output_has <literal> : against the last `run`.
assert_output_has() {
    printf '%s\n' "$output" | grep -qF -- "$1" || { echo "output lacks '$1':"; echo "$output"; return 1; }
}

assert_status() {
    [ "$status" -eq "$1" ] || { echo "status $status, want $1:"; echo "$output"; return 1; }
}

assert_failed() {
    [ "$status" -ne 0 ] || { echo "expected a failure, got status 0:"; echo "$output"; return 1; }
}

# ------------------------------------------- 13. worker-list / assign / pick

@test "worker-list prints the listed files in file order, skipping comments and blank lines" {
    printf '# header\n\nc.bats\n# middle\na.bats\n\nb.bats' > "$MOTHER_TESTS_DIR/worker-mode-files.txt"
    run "$TS" worker-list
    assert_status 0
    # the last entry has no trailing newline and must not be dropped
    [ "$output" = "$(printf 'c.bats\na.bats\nb.bats')" ]
}

@test "worker-assign is greedy LPT over the listed files only" {
    for f in a b c d e f g; do mk_bats "$f.bats"; done
    printf 'a.bats\t10\nb.bats\t9\nc.bats\t8\nd.bats\t3\ne.bats\t3\nf.bats\t2\ng.bats\t100\n' \
        > "$MOTHER_TESTS_DIR/shard-weights.tsv"
    mk_worker_list f.bats e.bats d.bats c.bats b.bats a.bats
    run "$TS" worker-assign 3
    assert_status 0
    got="$(printf '%s\n' "$output" | LC_ALL=C sort)"
    want="$(printf '1\ta.bats\t10\n1\tf.bats\t2\n2\tb.bats\t9\n2\te.bats\t3\n3\tc.bats\t8\n3\td.bats\t3')"
    [ "$got" = "$want" ]
}

@test "a new listed file with no weight is assigned automatically at the median weight" {
    for f in a b c z; do mk_bats "$f.bats"; done
    printf 'a.bats\t10\nb.bats\t2\nc.bats\t4\n' > "$MOTHER_TESTS_DIR/shard-weights.tsv"
    mk_worker_list a.bats b.bats c.bats z.bats
    run "$TS" worker-assign 3
    assert_status 0
    [ "$(printf '%s\n' "$output" | awk -F'\t' '$2 == "z.bats"' | wc -l | tr -d ' ')" = "1" ]
    [ "$(printf '%s\n' "$output" | awk -F'\t' '$2 == "z.bats" { print $3 }')" = "4" ]
}

@test "worker-pick returns a shard's files heaviest first and is deterministic" {
    for f in a b c d e f; do mk_bats "$f.bats"; done
    printf 'a.bats\t10\nb.bats\t9\nc.bats\t8\nd.bats\t3\ne.bats\t3\nf.bats\t2\n' \
        > "$MOTHER_TESTS_DIR/shard-weights.tsv"
    mk_worker_list f.bats e.bats d.bats c.bats b.bats a.bats
    run "$TS" worker-pick 1 3
    assert_status 0
    [ "$output" = "$(printf 'a.bats\nf.bats')" ]
    run "$TS" worker-pick 3 3
    assert_status 0
    [ "$output" = "$(printf 'c.bats\nd.bats')" ]
    [ "$("$TS" worker-pick 2 3)" = "$("$TS" worker-pick 2 3)" ]
}

@test "worker-pick rejects out-of-range or non-integer shard numbers" {
    mk_bats a.bats; mk_bats b.bats
    mk_worker_list a.bats b.bats
    run "$TS" worker-pick 2 2
    assert_status 0
    [ -n "$output" ]
    for spec in "0 2" "3 2" "x 2" "1 y" "1 0" "-1 2"; do
        # shellcheck disable=SC2086
        run "$TS" worker-pick $spec
        assert_failed
    done
}

# ------------------------------------------- 14. worker-check

worker_check_fixture() {
    mk_bats a.bats; mk_bats b.bats; mk_bats c.bats
    mk_worker_list a.bats b.bats c.bats
}

worker_check_accepts() { # <W> <expected matrix>
    local out rc=0
    out="$("$TS" worker-check "$1" 2>"$FX/wc.err")" || rc=$?
    [ "$rc" -eq 0 ] || { echo "worker-check $1 failed ($rc):"; cat "$FX/wc.err"; return 1; }
    [ "$out" = "$2" ] || { echo "stdout '$out', want '$2'"; return 1; }
}

# worker_check_rejects <W> [needle] : non-zero, no matrix on stdout, and the needle is named.
worker_check_rejects() {
    local out rc=0
    out="$("$TS" worker-check "$1" 2>"$FX/wc.err")" || rc=$?
    [ "$rc" -ne 0 ] || { echo "worker-check '$1' accepted: $out"; return 1; }
    case "$out" in *'[1'*) echo "a matrix reached stdout: $out"; return 1 ;; esac
    [ -z "${2:-}" ] || { printf '%s\n' "$out"; cat "$FX/wc.err"; } | grep -qF -- "$2" \
        || { echo "message does not name '$2':"; cat "$FX/wc.err"; return 1; }
}

@test "worker-check prints the matrix JSON on stdout and a per-shard table on stderr" {
    worker_check_fixture
    worker_check_accepts 2 "[1,2]"
    [ "$(grep -c . "$FX/wc.err")" -ge 2 ]
    # as many shards as files is the upper bound and is allowed
    worker_check_accepts 3 "[1,2,3]"
}

@test "worker-check fails when a listed file does not exist" {
    worker_check_fixture
    worker_check_accepts 2 "[1,2]"
    mk_worker_list a.bats ghost.bats c.bats
    worker_check_rejects 2 ghost.bats
}

@test "worker-check fails when a listed file is not a top-level bats file" {
    worker_check_fixture
    worker_check_accepts 2 "[1,2]"
    mkdir -p "$MOTHER_TESTS_DIR/sub"
    printf '@test "x" {\n  true\n}\n' > "$MOTHER_TESTS_DIR/sub/deep.bats"
    mk_worker_list a.bats sub/deep.bats
    worker_check_rejects 2 sub/deep.bats
    echo "notes" > "$MOTHER_TESTS_DIR/notes.txt"
    mk_worker_list a.bats notes.txt
    worker_check_rejects 2 notes.txt
}

@test "worker-check fails when a file is listed twice" {
    worker_check_fixture
    worker_check_accepts 2 "[1,2]"
    mk_worker_list a.bats b.bats c.bats b.bats
    worker_check_rejects 2 b.bats
}

@test "worker-check fails when a listed file is tagged macOS-only" {
    worker_check_fixture
    worker_check_accepts 2 "[1,2]"
    mk_macos_bats b.bats
    worker_check_rejects 2 b.bats
}

@test "worker-check fails when the list is empty or the list file is missing" {
    worker_check_fixture
    worker_check_accepts 2 "[1,2]"
    printf '# only comments\n\n' > "$MOTHER_TESTS_DIR/worker-mode-files.txt"
    worker_check_rejects 1 worker-mode-files.txt
    rm -f "$MOTHER_TESTS_DIR/worker-mode-files.txt"
    worker_check_rejects 1 worker-mode-files.txt
}

@test "worker-check fails for more shards than listed files or an invalid shard count" {
    worker_check_fixture
    worker_check_accepts 3 "[1,2,3]"
    worker_check_rejects 4
    worker_check_rejects 0
    worker_check_rejects x
    worker_check_rejects ""
}

# ------------------------------------------- 15. verify-ran

# mk_timings <artifact dir name> <file>... : $TD/<name>/timings.tsv with one line per file.
mk_timings() {
    local d="$TD/$1" f
    shift
    mkdir -p "$d"
    : > "$d/timings.tsv"
    for f in "$@"; do printf '%s\t1\n' "$f" >> "$d/timings.tsv"; done
}

# Linux set a,b,c,d (m is macOS-only); worker list a,c; 2 shards of each, all ran.
verify_fixture() {
    mk_bats a.bats; mk_bats b.bats; mk_bats c.bats; mk_bats d.bats; mk_macos_bats m.bats
    mk_worker_list a.bats c.bats
    TD="$FX/timings"
    mk_timings bats-timings-1 a.bats b.bats
    mk_timings bats-timings-2 c.bats d.bats
    mk_timings bats-worker-timings-1 a.bats
    mk_timings bats-worker-timings-2 c.bats
}

verify_accepts() {
    run "$TS" verify-ran "$TD" 2 2
    assert_status 0
}

# verify_rejects <needle>... : non-zero and every needle is named.
verify_rejects() {
    local n
    run "$TS" verify-ran "$TD" 2 2
    assert_failed || return 1
    for n in "$@"; do assert_output_has "$n" || return 1; done
}

@test "verify-ran accepts a run where every assigned file ran exactly once" {
    verify_fixture
    verify_accepts
}

@test "verify-ran fails when a Linux file did not run" {
    verify_fixture
    verify_accepts
    mk_timings bats-timings-2 c.bats
    verify_rejects d.bats
}

@test "verify-ran does not let a worker-shard run stand in for a missing Linux run" {
    verify_fixture
    verify_accepts
    mk_timings bats-timings-1 b.bats
    verify_rejects a.bats
}

@test "verify-ran does not let a Linux-shard run stand in for a missing worker run" {
    verify_fixture
    verify_accepts
    mk_timings bats-worker-timings-2
    verify_rejects c.bats
}

@test "verify-ran fails when a file ran in two Linux shards or twice in one" {
    verify_fixture
    verify_accepts
    mk_timings bats-timings-2 c.bats d.bats a.bats
    verify_rejects a.bats
    mk_timings bats-timings-2 c.bats d.bats d.bats
    verify_rejects d.bats
}

@test "verify-ran fails when a file ran in two worker shards" {
    verify_fixture
    verify_accepts
    mk_timings bats-worker-timings-2 c.bats a.bats
    verify_rejects a.bats
}

@test "verify-ran fails on a stray file nobody assigned" {
    verify_fixture
    verify_accepts
    mk_timings bats-timings-2 c.bats d.bats stray.bats
    verify_rejects stray.bats
    mk_timings bats-timings-2 c.bats d.bats m.bats
    verify_rejects m.bats
    mk_timings bats-timings-2 c.bats d.bats
    mk_timings bats-worker-timings-2 c.bats b.bats
    verify_rejects b.bats
}

@test "verify-ran names every file at fault, not just the first" {
    verify_fixture
    verify_accepts
    mk_timings bats-timings-2 c.bats zz-stray.bats
    mk_timings bats-worker-timings-1
    verify_rejects d.bats zz-stray.bats a.bats
}

@test "verify-ran fails when a shard artifact is missing even though every file ran" {
    verify_fixture
    verify_accepts
    mk_timings bats-timings-1 a.bats b.bats c.bats d.bats
    rm -f "$TD/bats-timings-2/timings.tsv"; rmdir "$TD/bats-timings-2"
    verify_rejects bats-timings-2
    mk_timings bats-timings-1 a.bats b.bats
    mk_timings bats-timings-2 c.bats d.bats
    verify_accepts
    mk_timings bats-worker-timings-1 a.bats c.bats
    rm -f "$TD/bats-worker-timings-2/timings.tsv"; rmdir "$TD/bats-worker-timings-2"
    verify_rejects bats-worker-timings-2
}

@test "verify-ran fails when a shard directory has no timings.tsv" {
    verify_fixture
    verify_accepts
    mk_timings bats-timings-1 a.bats b.bats c.bats d.bats
    rm -f "$TD/bats-timings-2/timings.tsv"
    verify_rejects bats-timings-2
    mk_timings bats-timings-1 a.bats b.bats
    mk_timings bats-timings-2 c.bats d.bats
    mk_timings bats-worker-timings-1 a.bats c.bats
    rm -f "$TD/bats-worker-timings-2/timings.tsv"
    verify_rejects bats-worker-timings-2
}

@test "verify-ran fails on an extra shard directory, even an empty one" {
    verify_fixture
    verify_accepts
    mk_timings bats-timings-3
    verify_rejects bats-timings-3
    rm -f "$TD/bats-timings-3/timings.tsv"; rmdir "$TD/bats-timings-3"
    verify_accepts
    mk_timings bats-worker-timings-3
    verify_rejects bats-worker-timings-3
}

@test "verify-ran fails when the timings dir is missing or the shard counts are invalid" {
    verify_fixture
    verify_accepts
    run "$TS" verify-ran "$FX/no-such-dir" 2 2
    assert_failed
    for spec in "x 2" "2 y" "3 2" "2 3" "2"; do
        # shellcheck disable=SC2086
        run "$TS" verify-ran "$TD" $spec
        assert_failed
    done
}

@test "verify-ran accepts the timings that real Linux and worker shard runs write" {
    for f in a b c d; do mk_marker_bats "$f.bats"; done
    mk_macos_bats m.bats
    mk_worker_list a.bats c.bats
    TD="$FX/timings"
    for n in 1 2; do
        MOTHER_TEST_OUT="$TD/bats-timings-$n" run "$RT" --shard "$n/2"
        assert_status 0
        MOTHER_TEST_OUT="$TD/bats-worker-timings-$n" run "$RT" --worker-shard "$n/2"
        assert_status 0
    done
    verify_accepts
}

# /bin/bash is 3.2 on macOS, where a parse slip can turn a red verdict into a silent pass.
@test "verify-ran and ci-ok.sh still fail on a missing file under /bin/bash" {
    ciok_fixture
    run /bin/bash "$TS" verify-ran "$TD" 2 2
    assert_status 0
    mk_timings bats-worker-timings-2
    run /bin/bash "$TS" verify-ran "$TD" 2 2
    assert_status 1
    assert_output_has "worker file did not run: c.bats"
    # test-shards.sh is started by its shebang: put /bin/bash first so `env bash` picks it too
    mkdir -p "$FX/oldbash" && ln -sf /bin/bash "$FX/oldbash/bash"
    PATH="$FX/oldbash:$PATH" run /bin/bash "$CIOK" "$NJ" "$TD"
    ciok_is_red
    assert_output_has c.bats
}

# ------------------------------------------- 16. run-tests.sh --worker-shard

@test "--worker-shard rejects malformed or out-of-range specs and runs nothing" {
    mk_marker_bats a.bats
    mk_worker_list a.bats
    for spec in 0/3 4/3 x/y 3 " " "1/x"; do
        run "$RT" --worker-shard "$spec"
        assert_failed
        run "$RT" "--worker-shard=$spec"
        assert_failed
    done
    run "$RT" --worker-shard
    assert_failed
    [ ! -s "$STUB_GO_LOG" ]
    [ ! -d "$MOTHER_TEST_OUT/tap" ]
    [ ! -f "$MARKER_DIR/a.bats" ]
    run "$RT" --worker-shard 1/1
    assert_status 0
    [ "$(lines_in "$MARKER_DIR/a.bats")" -eq 1 ]
}

@test "--worker-shard runs its files in worker dispatch mode, in both spellings; --shard does not" {
    mk_mode_bats a.bats
    mk_worker_list a.bats
    run "$RT" --worker-shard 1/1
    assert_status 0
    run "$RT" --worker-shard=1/1
    assert_status 0
    run "$RT" --shard 1/1
    assert_status 0
    [ "$(cat "$MARKER_DIR/a.bats")" = "$(printf 'worker\nworker\nunset')" ]
}

@test "--worker-shard 1/2 and 2/2 run every listed file exactly once and no unlisted file" {
    for f in a b c d e x; do mk_marker_bats "$f.bats"; done
    mk_worker_list a.bats b.bats c.bats d.bats e.bats
    for n in 1 2; do
        run "$RT" --worker-shard "$n/2"
        assert_status 0
        # the timings of a shard are exactly its own picks
        [ "$(cut -f1 "$MOTHER_TEST_OUT/timings.tsv" | LC_ALL=C sort)" = "$("$TS" worker-pick "$n" 2 | LC_ALL=C sort)" ]
    done
    for f in a b c d e; do [ "$(lines_in "$MARKER_DIR/$f.bats")" -eq 1 ]; done
    [ ! -f "$MARKER_DIR/x.bats" ]
}

@test "--worker-shard builds the broker, skips the Go half, and a build failure fails the shard" {
    mk_marker_bats a.bats
    mk_worker_list a.bats
    run "$RT" --worker-shard 1/1
    assert_status 0
    grep -q ' build ' "$STUB_GO_LOG"
    [ "$(grep -cE ' (test|vet) |^gofmt' "$STUB_GO_LOG")" = "0" ]
    export STUB_GO_FAIL_BUILD=1
    run "$RT" --worker-shard 1/1
    assert_failed
    [ "$(lines_in "$MARKER_DIR/a.bats")" -eq 1 ]
}

@test "--worker-shard is red when a file fails and still runs the rest" {
    mk_failing_bats a.bats
    mk_marker_bats b.bats
    mk_worker_list a.bats b.bats
    run "$RT" --worker-shard 1/1
    assert_failed
    assert_output_has "FAIL a.bats"
    [ "$(lines_in "$MARKER_DIR/b.bats")" -eq 1 ]
}

@test "--worker-shard does not run worker-check itself" {
    mk_marker_bats a.bats
    # a macOS tag makes worker-check reject the list; the shard runner just runs its pick
    { echo "# requires: macos"; cat "$MOTHER_TESTS_DIR/a.bats"; } > "$FX/tagged" && cp "$FX/tagged" "$MOTHER_TESTS_DIR/a.bats"
    mk_worker_list a.bats
    run "$RT" --worker-shard 1/1
    assert_status 0
    [ "$(lines_in "$MARKER_DIR/a.bats")" -eq 1 ]
}

@test "--shard with an empty pick is red, not a silent pass" {
    mk_marker_bats a.bats
    run "$RT" --shard 2/2
    assert_status 1
    assert_output_has "run-tests: shard 2/2 has no files"
    [ ! -f "$MARKER_DIR/a.bats" ]
}

@test "--worker-shard with an empty pick is red, not a silent pass" {
    mk_marker_bats a.bats
    mk_worker_list a.bats
    run "$RT" --worker-shard 2/2
    assert_status 1
    assert_output_has "run-tests: shard 2/2 has no files"
    [ ! -f "$MARKER_DIR/a.bats" ]
}

# ------------------------------------------- 17. ci-ok.sh

good_needs() {
    cat <<'EOF'
{"go":{"result":"success","outputs":{}},
 "shard-plan":{"result":"success","outputs":{"matrix":"[1,2]"}},
 "bats":{"result":"success","outputs":{}},
 "bats-macos":{"result":"success","outputs":{}},
 "bats-worker-mode":{"result":"success","outputs":{}}}
EOF
}

ciok_fixture() {
    CIOK="$SCRIPTS/ci-ok.sh"
    verify_fixture
    export SHARDS=2 WORKER_SHARDS=2
    NJ="$FX/needs.json"
    good_needs > "$NJ"
}

mutate_needs() { # <jq filter> : rewrite the needs file from the good one
    good_needs | jq -c "$1" > "$NJ"
}

ciok_accepts() {
    run "$CIOK" "$NJ" "$TD"
    assert_status 0 || return 1
    [ "$(printf '%s\n' "$output" | grep -c '^::error')" = "0" ] || { echo "$output"; return 1; }
}

# ciok_is_red : exit 1 exactly, with at least one ::error:: line.
ciok_is_red() {
    assert_status 1 || return 1
    printf '%s\n' "$output" | grep -q '^::error::' || { echo "no ::error:: line:"; echo "$output"; return 1; }
}

# error_names <word> : some ::error:: line names exactly this job or variable (`bats` is not `bats-macos`).
error_names() {
    printf '%s\n' "$output" | grep '^::error' | grep -qE -- "(^|[^A-Za-z0-9_-])$1([^A-Za-z0-9_-]|\$)" \
        || { echo "no ::error:: line names '$1':"; echo "$output"; return 1; }
}

@test "ci-ok.sh is green when every job succeeded and every file ran" {
    ciok_fixture
    ciok_accepts
}

@test "ci-ok.sh reads the JSON from a named environment variable as well as from a file" {
    ciok_fixture
    export NEEDS_JSON
    NEEDS_JSON="$(good_needs)"
    # a file of the same name in the cwd does not shadow the variable
    echo '{}' > "$FX/NEEDS_JSON"
    cd "$FX"
    run "$CIOK" NEEDS_JSON "$TD"
    assert_status 0
    NEEDS_JSON="$(good_needs | jq -c '.go.result = "failure"')"
    run "$CIOK" NEEDS_JSON "$TD"
    ciok_is_red
    error_names go
}

@test "ci-ok.sh writes a job result table to the step summary, green or red" {
    ciok_fixture
    export GITHUB_STEP_SUMMARY="$FX/summary.md"
    : > "$GITHUB_STEP_SUMMARY"
    ciok_accepts
    grep -qF '| job | result |' "$GITHUB_STEP_SUMMARY"
    grep -qF '| go | success |' "$GITHUB_STEP_SUMMARY"
    grep -qF '| bats-worker-mode | success |' "$GITHUB_STEP_SUMMARY"
    : > "$GITHUB_STEP_SUMMARY"
    mutate_needs '.bats.result = "failure"'
    run "$CIOK" "$NJ" "$TD"
    ciok_is_red
    grep -qF '| bats | failure |' "$GITHUB_STEP_SUMMARY"
}

@test "ci-ok.sh is red for any result other than success" {
    ciok_fixture
    ciok_accepts
    for filter in '.["bats-worker-mode"].result = "failure"' \
                  '.["bats-worker-mode"].result = "cancelled"' \
                  '.["bats-worker-mode"].result = "skipped"' \
                  '.["bats-worker-mode"].result = ""' \
                  'del(.["bats-worker-mode"].result)'; do
        mutate_needs "$filter"
        run "$CIOK" "$NJ" "$TD"
        ciok_is_red
        error_names bats-worker-mode
    done
}

@test "ci-ok.sh is red when any one of the jobs failed, expected or not" {
    ciok_fixture
    ciok_accepts
    for job in go shard-plan bats bats-macos bats-worker-mode newly-added; do
        mutate_needs ".[\"$job\"] = {\"result\": \"failure\", \"outputs\": {}}"
        run "$CIOK" "$NJ" "$TD"
        ciok_is_red
        error_names "$job"
    done
}

@test "ci-ok.sh is red when an expected job is absent from the JSON" {
    ciok_fixture
    ciok_accepts
    for job in go shard-plan bats bats-macos bats-worker-mode; do
        mutate_needs "del(.[\"$job\"])"
        run "$CIOK" "$NJ" "$TD"
        ciok_is_red
        error_names "$job"
    done
}

@test "ci-ok.sh is red on empty, invalid or non-object input" {
    ciok_fixture
    ciok_accepts
    for body in '' '   ' 'not json' '{"go":' '{}' '[]' 'null' '"success"'; do
        printf '%s' "$body" > "$NJ"
        run "$CIOK" "$NJ" "$TD"
        ciok_is_red || { echo "input: '$body'"; return 1; }
        export NEEDS_JSON="$body"
        run "$CIOK" NEEDS_JSON "$TD"
        ciok_is_red || { echo "env input: '$body'"; return 1; }
    done
    unset NEEDS_JSON
    run "$CIOK" NEEDS_JSON "$TD"
    ciok_is_red
    run "$CIOK" "$FX/no-such-needs.json" "$TD"
    ciok_is_red
}

@test "ci-ok.sh prints one error line for every reason" {
    ciok_fixture
    ciok_accepts
    mutate_needs '.go.result = "failure" | .bats.result = "cancelled" | del(.["bats-macos"])'
    run "$CIOK" "$NJ" "$TD"
    ciok_is_red
    error_names go
    error_names bats
    error_names bats-macos
    [ "$(printf '%s\n' "$output" | grep -c '^::error::')" = "3" ]
}

@test "ci-ok.sh is red when every job succeeded but a file did not run" {
    ciok_fixture
    ciok_accepts
    mk_timings bats-worker-timings-2
    run "$CIOK" "$NJ" "$TD"
    ciok_is_red
    assert_output_has c.bats
    mk_timings bats-worker-timings-2 c.bats
    mk_timings bats-timings-2 c.bats
    run "$CIOK" "$NJ" "$TD"
    ciok_is_red
    assert_output_has d.bats
}

@test "ci-ok.sh is red when the timings dir is missing" {
    ciok_fixture
    ciok_accepts
    run "$CIOK" "$NJ" "$FX/no-such-dir"
    ciok_is_red
}

@test "ci-ok.sh is red when SHARDS or WORKER_SHARDS is missing, non-integer or wrong" {
    ciok_fixture
    ciok_accepts
    for var in SHARDS WORKER_SHARDS; do
        for val in __unset__ "" x 2x; do
            export SHARDS=2 WORKER_SHARDS=2
            if [ "$val" = __unset__ ]; then unset "$var"; else export "$var=$val"; fi
            run "$CIOK" "$NJ" "$TD"
            ciok_is_red
            error_names "$var"
        done
        export SHARDS=2 WORKER_SHARDS=2
        export "$var=3"
        run "$CIOK" "$NJ" "$TD"
        ciok_is_red
    done
}

@test "ci-ok.sh skips the ran-exactly-once check when a job already failed, and says so" {
    ciok_fixture
    ciok_accepts
    mk_timings bats-timings-2 c.bats
    mutate_needs '.bats.result = "failure"'
    run "$CIOK" "$NJ" "$TD"
    ciok_is_red
    printf '%s\n' "$output" | grep -qi 'skip'
    [ "$(printf '%s\n' "$output" | grep -cF d.bats)" = "0" ]
}

@test "ci-ok.sh declares the expected job list once, on one line" {
    [ "$(grep -c '^EXPECTED_JOBS=' "$SCRIPTS/ci-ok.sh")" = "1" ]
    grep -qx 'EXPECTED_JOBS="go shard-plan bats bats-macos bats-worker-mode"' "$SCRIPTS/ci-ok.sh"
}

# ------------------------------------------- 18. PR-check workflow wiring

workflow_file() { echo "$_PLUGIN_DIR/../../.github/workflows/test.yml"; }

# stdin: workflow without comment lines. stdout: the body of job <key>.
job_block() {
    awk -v head="  $1:" '
        $0 == head { on = 1; next }
        on && (/^  [^ ]/ || /^[^ ]/) { on = 0 }
        on'
}

# check_workflow <file> : prints `wiring: <code>: ...` per problem; non-zero when there is any.
check_workflow() {
    local src ciok worker plan expected needs verdict step bad=0
    src="$(grep -v '^[[:space:]]*#' "$1")"
    ciok="$(printf '%s\n' "$src" | job_block ci-ok)"
    worker="$(printf '%s\n' "$src" | job_block bats-worker-mode)"
    plan="$(printf '%s\n' "$src" | job_block shard-plan)"
    _bad() { echo "wiring: $1: $2"; bad=1; }
    _has() { printf '%s\n' "$1" | grep -qE -- "$2"; }

    # --- the required check itself
    [ -n "$ciok" ] || _bad job-key "no job keyed ci-ok"
    _has "$ciok" '^    name: ci-ok[[:space:]]*$' || _bad job-name "the ci-ok job is not named ci-ok"
    expected="$(sed -n 's/^EXPECTED_JOBS="\(.*\)"$/\1/p' "$SCRIPTS/ci-ok.sh" 2>/dev/null | tr ' ' '\n' | grep . | LC_ALL=C sort)"
    needs="$(printf '%s\n' "$ciok" | awk '
        /^    needs:/ { on = 1; sub(/^    needs:/, ""); print; next }
        on && /^      - / { sub(/^      - /, ""); print; next }
        { on = 0 }' | tr '][,' '   ' | tr ' ' '\n' | grep . | LC_ALL=C sort)"
    { [ -n "$expected" ] && [ "$needs" = "$expected" ]; } \
        || _bad needs "ci-ok needs [$(echo $needs)], ci-ok.sh expects [$(echo $expected)]"
    _has "$ciok" '^    if: (always\(\)|\$\{\{ *always\(\) *\}\})[[:space:]]*$' || _bad always "ci-ok lacks if: always()"
    _has "$ciok" 'toJSON\(needs\)' || _bad needs-json "ci-ok does not pass toJSON(needs)"

    # --- the verdict is ci-ok.sh's exit status and nothing else
    verdict="$(printf '%s\n' "$ciok" | grep -F 'scripts/ci-ok.sh')"
    { [ "$(printf '%s\n' "$verdict" | grep -c .)" = "1" ] \
        && _has "$verdict" '^ +(- )?run: (bash )?(\./)?plugins/mother/scripts/ci-ok\.sh( [^|&;]*)?$'; } \
        || _bad verdict "the verdict must be one single-line run of ci-ok.sh: '$verdict'"
    step="$(printf '%s\n' "$ciok" | awk '
        function flush() { if (buf ~ /scripts\/ci-ok\.sh/) printf "%s", buf; buf = "" }
        /^      - / { flush() }
        { buf = buf $0 "\n" }
        END { flush() }')"
    if printf '%s\n' "$step" | grep -E '^(      - |        )if:' | grep -qvF 'always()'; then
        _bad verdict-step "the verdict step can be skipped by an if:"
    fi
    # continue-on-error is tolerated on artifact downloads only (verify-ran then fails closed)
    printf '%s\n' "$src" | awk '
        function flush() { if (coe && !dl) n++; coe = 0; dl = 0 }
        /^      - / || /^  [^ ]/ { flush() }
        /uses: actions\/download-artifact/ { dl = 1 }
        /continue-on-error:/ && !/continue-on-error:[[:space:]]*false[[:space:]]*$/ { coe = 1 }
        END { flush(); exit n ? 1 : 0 }' || _bad continue-on-error "continue-on-error outside a download-artifact step"
    if printf '%s\n' "$src" | grep -F 'run-tests.sh' | grep -qF '||'; then
        _bad swallowed-exit "a run-tests.sh line swallows its exit status"
    fi

    # --- a required check must always report
    if printf '%s\n' "$src" | grep -qE "(^[[:space:]]*(-[[:space:]]+)?|[{,][[:space:]]*)[\"']?paths(-ignore)?[\"']?[[:space:]]*:"; then
        _bad paths "a paths / paths-ignore filter is present"
    fi

    # --- the worker-mode matrix
    printf '%s\n' "$src" | awk '/^env:/ { on = 1; next } /^[^ ]/ { on = 0 } on' \
        | grep -qE "^  WORKER_SHARDS:[[:space:]]*[\"']?[1-9][0-9]*[\"']?[[:space:]]*\$" \
        || _bad worker-shards-env "WORKER_SHARDS is not set in the workflow env"
    { _has "$plan" 'test-shards\.sh worker-check "\$WORKER_SHARDS"' && _has "$plan" '^      worker_matrix:'; } \
        || _bad worker-plan "shard-plan does not guard and publish the worker matrix"
    { _has "$worker" '^ +shard: \$\{\{ *fromJSON\(needs\.shard-plan\.outputs\.worker_matrix\) *\}\}' \
        && _has "$worker" '^    needs:.*shard-plan'; } \
        || _bad worker-matrix "bats-worker-mode does not take its matrix from shard-plan's worker_matrix"
    _has "$worker" "^ +MOTHER_TEST_DISPATCH_MODE:[[:space:]]*[\"']?worker[\"']?[[:space:]]*\$" \
        || _bad worker-mode "MOTHER_TEST_DISPATCH_MODE: worker is gone"
    _has "$worker" '^ +(- )?run: \./plugins/mother/scripts/run-tests\.sh --worker-shard "\$SHARD/\$WORKER_SHARDS"[[:space:]]*$' \
        || _bad worker-run "bats-worker-mode does not run run-tests.sh --worker-shard"
    _has "$worker" '^ +SHARD: \$\{\{ *matrix\.shard *\}\}' || _bad worker-shard-env "SHARD is not the matrix shard"
    { _has "$worker" '^ +name: bats-worker-timings-\$\{\{ *matrix\.shard *\}\}[[:space:]]*$' \
        && ! _has "$worker" 'name: bats-timings-'; } \
        || _bad worker-upload "worker timings are not uploaded as bats-worker-timings-<shard>"

    return "$bad"
}

real_workflow_is_wired() {
    check_workflow "$(workflow_file)" || { echo "the real workflow is not wired"; return 1; }
}

# assert_caught <code> <filter command...> : the real workflow passes, the filtered copy does not.
assert_caught() {
    local code="$1" copy="$FX/wf.yml"
    shift
    real_workflow_is_wired || return 1
    "$@" < "$(workflow_file)" > "$copy" || return 1
    if cmp -s "$(workflow_file)" "$copy"; then echo "mutation changed nothing: $*"; return 1; fi
    run check_workflow "$copy"
    assert_failed || return 1
    assert_output_has "wiring: $code:"
}

# insert_after <awk regex> <line> : stdin filter.
insert_after() {
    awk -v re="$1" -v add="$2" '{ print } $0 ~ re { print add }'
}

VERDICT_RE='run: .*scripts/ci-ok[.]sh'

@test "the real PR-check workflow is wired to ci-ok.sh and the worker shards" {
    real_workflow_is_wired
    grep -qE '^  WORKER_SHARDS:[[:space:]]*"?3"?[[:space:]]*$' "$(workflow_file)"
}

@test "wiring allows comments about paths and continue-on-error on artifact downloads" {
    real_workflow_is_wired
    { echo "# paths: and paths-ignore: are forbidden here"
      insert_after 'uses: actions/download-artifact' '        continue-on-error: true' < "$(workflow_file)"
    } > "$FX/wf.yml"
    run check_workflow "$FX/wf.yml"
    assert_status 0
}

@test "wiring fails when ci-ok needs differ from the jobs ci-ok.sh expects" {
    assert_caught needs sed -E '/^    needs: \[/ s/(, )?bats-worker-mode//'
    assert_caught needs sed -E 's/^(    needs: \[)/\1extra-job, /'
}

@test "wiring fails when ci-ok loses if: always()" {
    assert_caught always sed -E '/^    if: (\$\{\{ )?always\(\)/d'
}

@test "wiring fails when the ci-ok job is renamed or re-keyed" {
    assert_caught job-name sed 's/^    name: ci-ok$/    name: all-green/'
    assert_caught job-key sed 's/^  ci-ok:$/  ci-green:/'
}

@test "wiring fails when a paths or paths-ignore filter appears" {
    assert_caught paths insert_after '^  pull_request:' "    paths: ['plugins/**']"
    assert_caught paths insert_after '^    branches:' "    paths-ignore: ['docs/**']"
    assert_caught paths sed 's/^  pull_request:$/  pull_request: {paths: [plugins]}/'
}

@test "wiring fails when the verdict comes from something other than ci-ok.sh" {
    assert_caught verdict sed -E 's#^( *(- )?run: ).*scripts/ci-ok[.]sh.*#\1echo green#'
    assert_caught verdict sed -E "/run: .*scripts\/ci-ok[.]sh/ s/\$/ || true/"
    assert_caught verdict sed -E "/run: .*scripts\/ci-ok[.]sh/ s/\$/; exit 0/"
    assert_caught needs-json sed -E 's/toJSON\(needs\)/toJSON(github)/'
}

@test "wiring fails when the verdict or a test job can fail without turning red" {
    assert_caught continue-on-error insert_after "$VERDICT_RE" '        continue-on-error: true'
    assert_caught continue-on-error insert_after '^  ci-ok:$' '    continue-on-error: true'
    assert_caught continue-on-error insert_after '^  bats-worker-mode:$' '    continue-on-error: true'
    assert_caught verdict-step insert_after "$VERDICT_RE" '        if: false'
    assert_caught swallowed-exit sed -E '/run: .*run-tests[.]sh --worker-shard/ s/$/ || true/'
}

@test "wiring fails when WORKER_SHARDS is not set in env" {
    assert_caught worker-shards-env sed -E '/^  WORKER_SHARDS:/d'
}

@test "wiring fails when the worker matrix is not the one shard-plan checked" {
    assert_caught worker-matrix sed 's/outputs\.worker_matrix/outputs.matrix/'
    assert_caught worker-plan sed 's/test-shards\.sh worker-check/test-shards.sh check/'
}

@test "wiring fails when the worker job stops running worker-mode shards or uploading their timings" {
    assert_caught worker-mode sed -E '/MOTHER_TEST_DISPATCH_MODE:/d'
    assert_caught worker-run sed 's/run-tests\.sh --worker-shard "\$SHARD\/\$WORKER_SHARDS"/run-tests.sh --shard "$SHARD\/$WORKER_SHARDS"/'
    assert_caught worker-upload sed 's/name: bats-worker-timings-/name: bats-timings-worker-/'
}

# ------------------------------------------- 19. the real worker list

# The entries of the REAL list, read without the script under test.
real_worker_entries() {
    grep -v -e '^#' -e '^[[:space:]]*$' "$_PLUGIN_DIR/tests/worker-mode-files.txt"
}

@test "every real worker-mode file lands in exactly one worker shard for W=1, 3 and 12" {
    unset MOTHER_TESTS_DIR MOTHER_BROKER_DIR
    [ "$("$TS" worker-list)" = "$(real_worker_entries)" ]
    want="$(real_worker_entries | LC_ALL=C sort)"
    for w in 1 3 12; do
        got=""
        n=1
        while [ "$n" -le "$w" ]; do
            got="$got$("$TS" worker-pick "$n" "$w")
"
            n=$((n + 1))
        done
        [ "$(printf '%s' "$got" | grep . | LC_ALL=C sort)" = "$want" ] || { echo "W=$w:"; echo "$got"; return 1; }
    done
}

@test "the real worker list passes worker-check with 3 shards" {
    unset MOTHER_TESTS_DIR MOTHER_BROKER_DIR
    out="$("$TS" worker-check 3 2>/dev/null)"
    [ "$out" = "[1,2,3]" ]
}

@test "the real worker plan gives failover_resume.bats a shard of its own" {
    unset MOTHER_TESTS_DIR MOTHER_BROKER_DIR
    plan="$("$TS" worker-assign 3)"
    shard="$(printf '%s\n' "$plan" | awk -F'\t' '$2 == "failover_resume.bats" { print $1 }')"
    [ -n "$shard" ]
    [ "$(printf '%s\n' "$plan" | awk -F'\t' -v s="$shard" '$1 == s' | wc -l | tr -d ' ')" = "1" ]
}
