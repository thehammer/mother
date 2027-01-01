#!/usr/bin/env bats
# dependencies.bats — behavioral contract for dependency gating.
#
# A queued job with `depends_on` must not start until every dependency has
# actually SHIPPED — not merely "state == succeeded". A succeeded dependency
# whose PR is still open (or closed unmerged) has not delivered its work, so
# dependents wait (or are flagged blocked) instead of racing ahead. The
# system never cancels a dependent on its own; the operator decides.
#
# Interfaces exercised (lib/state.sh, sourced directly):
#   _dep_state <id>           — job state, falling back to the archive, else "missing"
#   _dep_record <id>          — path of the dependency's JSON (jobs, else archive); empty if missing
#   _dep_pr_merge_state <url> — merged | open | closed | unknown  (via `gh pr view`)
#   _dep_gate <id> <dependent-job-file>
#                             — satisfied | wait:<reason> | blocked:<reason>
#
# A merged PR is not enough: the work must have reached the DEPENDENT's base
# branch (directly, by containment, or through a chain of further PRs). The
# `gh` stand-in and its fixtures live in dep_gh_mock.bash.
#   _promote_ready            — queued -> ready when all deps satisfied; records .dep_wait otherwise
#
# Time-dependent tests (poll-interval expiry) sleep a couple of seconds; that
# is the price of not reaching into cache internals.

load 'test_helper'
load 'dep_gh_mock'

PR_URL="https://github.com/Carefeed/test/pull/77"

setup() {
    setup_mother_env
    # Short, explicit defaults; individual tests override.
    export MOTHER_DEP_PR_POLL_INTERVAL=3600
    export MOCK_GH_STATE=OPEN
    export MOCK_GH_EXIT=0
    unset MOCK_GH_BASE MOCK_GH_SHA MOCK_GH_DEFAULT_BRANCH MOCK_GH_FAIL
    _install_gh
}

teardown() {
    teardown_mother_env
}

# ---------------------------------------------------------------------------
# helpers

# Run a snippet with lib/state.sh sourced, the way bin/mother would.
_st() {
    bash -c "set -u; source '$_LIB_DIR/state.sh'; $*"
}

# A succeeded dependency that opened a PR.
_make_dep_with_pr() {
    make_job "$1" "succeeded" ".pr_url = \"$PR_URL\""
}

# A queued dependent on the given dependency ids.
_make_dependent() {
    local id="$1"; shift
    local deps
    deps=$(printf '%s\n' "$@" | jq -R . | jq -sc .)
    make_job "$id" "queued" ".depends_on = $deps"
}

_event_count() {
    local id="$1" kind="$2"
    if [ -f "$EVENTS_DIR/$id.jsonl" ]; then
        jq -c "select(.kind == \"$kind\")" "$EVENTS_DIR/$id.jsonl" | wc -l | tr -d ' '
    else
        echo 0
    fi
}

# ---------------------------------------------------------------------------
# _dep_record

@test "_dep_record: prints the live job JSON path" {
    make_job "dep-live" "succeeded"
    run _st "_dep_record dep-live"
    [ "$status" -eq 0 ]
    [ "$output" = "$JOBS_DIR/dep-live.json" ]
}

@test "_dep_record: finds a dependency that exists only in the archive" {
    mkdir -p "$ARCHIVE_DIR/2026-09"
    jq -n '{id:"dep-arch", state:"succeeded", no_pr:true}' > "$ARCHIVE_DIR/2026-09/dep-arch.json"
    run _st "_dep_record dep-arch"
    [ "$status" -eq 0 ]
    [ "$output" = "$ARCHIVE_DIR/2026-09/dep-arch.json" ]
}

@test "_dep_record: prints nothing for an unknown dependency" {
    run _st "_dep_record no-such-dep"
    [ -z "$output" ]
}

# ---------------------------------------------------------------------------
# _dep_pr_merge_state

@test "_dep_pr_merge_state: reports merged, open and closed" {
    MOCK_GH_STATE=MERGED run _st "_dep_pr_merge_state '$PR_URL'"
    [ "$output" = "merged" ]

    rm -rf "$RUNNER_DIR/dep-pr-cache"
    MOCK_GH_STATE=OPEN run _st "_dep_pr_merge_state '$PR_URL'"
    [ "$output" = "open" ]

    rm -rf "$RUNNER_DIR/dep-pr-cache"
    MOCK_GH_STATE=CLOSED run _st "_dep_pr_merge_state '$PR_URL'"
    [ "$output" = "closed" ]
}

@test "_dep_pr_merge_state: reports unknown when gh fails" {
    MOCK_GH_EXIT=1 run _st "_dep_pr_merge_state '$PR_URL'"
    [ "$output" = "unknown" ]
}

@test "_dep_pr_merge_state: an open answer is cached within MOTHER_DEP_PR_POLL_INTERVAL" {
    export MOTHER_DEP_PR_POLL_INTERVAL=3600
    run _st "_dep_pr_merge_state '$PR_URL'; _dep_pr_merge_state '$PR_URL'; _dep_pr_merge_state '$PR_URL'"
    [ "$status" -eq 0 ]
    [ "$(_gh_call_count)" -eq 1 ]
}

@test "_dep_pr_merge_state: an open answer is re-queried once the poll interval has elapsed" {
    export MOTHER_DEP_PR_POLL_INTERVAL=1
    MOCK_GH_STATE=OPEN run _st "_dep_pr_merge_state '$PR_URL'"
    [ "$output" = "open" ]
    sleep 2
    MOCK_GH_STATE=MERGED run _st "_dep_pr_merge_state '$PR_URL'"
    [ "$output" = "merged" ]
    [ "$(_gh_call_count)" -eq 2 ]
}

@test "_dep_pr_merge_state: an unknown answer is retried after the poll interval, not cached forever" {
    export MOTHER_DEP_PR_POLL_INTERVAL=1
    MOCK_GH_EXIT=1 run _st "_dep_pr_merge_state '$PR_URL'"
    [ "$output" = "unknown" ]
    sleep 2
    MOCK_GH_STATE=MERGED MOCK_GH_EXIT=0 run _st "_dep_pr_merge_state '$PR_URL'"
    [ "$output" = "merged" ]
}

@test "_dep_pr_merge_state: merged is cached permanently (no further gh calls even with interval 0)" {
    export MOTHER_DEP_PR_POLL_INTERVAL=0
    MOCK_GH_STATE=MERGED run _st "_dep_pr_merge_state '$PR_URL'"
    [ "$output" = "merged" ]
    [ "$(_gh_call_count)" -eq 1 ]

    # Even if gh would now lie or fail, the merged answer stands.
    MOCK_GH_STATE=OPEN run _st "_dep_pr_merge_state '$PR_URL'; _dep_pr_merge_state '$PR_URL'"
    [ "$(echo "$output" | sort -u)" = "merged" ]
    [ "$(_gh_call_count)" -eq 1 ]
}

@test "_dep_pr_merge_state: closed is cached permanently" {
    export MOTHER_DEP_PR_POLL_INTERVAL=0
    MOCK_GH_STATE=CLOSED run _st "_dep_pr_merge_state '$PR_URL'"
    [ "$output" = "closed" ]
    MOCK_GH_STATE=OPEN run _st "_dep_pr_merge_state '$PR_URL'"
    [ "$output" = "closed" ]
    [ "$(_gh_call_count)" -eq 1 ]
}

# ---------------------------------------------------------------------------
# _dep_gate — one test per row of the table

@test "_dep_gate: a missing dependency is blocked:dep_missing" {
    run _st "_dep_gate ghost-dep"
    [ "$output" = "blocked:dep_missing" ]
}

@test "_dep_gate: a queued dependency is wait:dep_not_finished" {
    make_job "dep-x" "queued"
    run _st "_dep_gate dep-x"
    [ "$output" = "wait:dep_not_finished" ]
}

@test "_dep_gate: a ready dependency is wait:dep_not_finished" {
    make_job "dep-x" "ready"
    run _st "_dep_gate dep-x"
    [ "$output" = "wait:dep_not_finished" ]
}

@test "_dep_gate: a running dependency is wait:dep_not_finished" {
    make_job "dep-x" "running"
    run _st "_dep_gate dep-x"
    [ "$output" = "wait:dep_not_finished" ]
}

@test "_dep_gate: an awaiting dependency is wait:dep_not_finished" {
    make_job "dep-x" "awaiting"
    run _st "_dep_gate dep-x"
    [ "$output" = "wait:dep_not_finished" ]
}

@test "_dep_gate: a failed dependency is blocked:dep_failed" {
    make_job "dep-x" "failed" '.reason = "x"'
    run _st "_dep_gate dep-x"
    [ "$output" = "blocked:dep_failed" ]
}

@test "_dep_gate: a cancelled dependency is blocked:dep_cancelled" {
    make_job "dep-x" "cancelled"
    run _st "_dep_gate dep-x"
    [ "$output" = "blocked:dep_cancelled" ]
}

@test "_dep_gate: a succeeded no_pr dependency is satisfied without asking gh" {
    make_job "dep-x" "succeeded" '.no_pr = true'
    run _st "_dep_gate dep-x"
    [ "$output" = "satisfied" ]
    [ "$(_gh_call_count)" -eq 0 ]
}

@test "_dep_gate: a succeeded dependency whose PR is merged is satisfied" {
    _make_dep_with_pr "dep-x"
    _make_dependent "child" "dep-x"
    MOCK_GH_STATE=MERGED run _st "_dep_gate dep-x '$JOBS_DIR/child.json'"
    [ "$output" = "satisfied" ]
}

@test "_dep_gate: a succeeded dependency whose PR is still open is wait:pr_open" {
    _make_dep_with_pr "dep-x"
    MOCK_GH_STATE=OPEN run _st "_dep_gate dep-x"
    [ "$output" = "wait:pr_open" ]
}

@test "_dep_gate: a succeeded dependency whose PR was closed unmerged is blocked:pr_closed_unmerged" {
    _make_dep_with_pr "dep-x"
    MOCK_GH_STATE=CLOSED run _st "_dep_gate dep-x"
    [ "$output" = "blocked:pr_closed_unmerged" ]
}

@test "_dep_gate: a succeeded dependency with gh failing is wait:pr_state_unknown (never blocked on a network wobble)" {
    _make_dep_with_pr "dep-x"
    MOCK_GH_EXIT=1 run _st "_dep_gate dep-x"
    [ "$output" = "wait:pr_state_unknown" ]
}

@test "_dep_gate: a succeeded dependency with no PR url and not no_pr is blocked:dep_no_pr_url" {
    make_job "dep-x" "succeeded"
    run _st "_dep_gate dep-x"
    [ "$output" = "blocked:dep_no_pr_url" ]
}

@test "_dep_gate: an archived succeeded no_pr dependency is found and satisfied" {
    mkdir -p "$ARCHIVE_DIR/2026-09"
    jq -n '{id:"dep-arch", state:"succeeded", no_pr:true}' > "$ARCHIVE_DIR/2026-09/dep-arch.json"
    run _st "_dep_gate dep-arch"
    [ "$output" = "satisfied" ]
}

@test "_dep_gate: an archived dependency with a merged PR is satisfied" {
    mkdir -p "$ARCHIVE_DIR/2026-09"
    jq -n --arg u "$PR_URL" '{id:"dep-arch", state:"succeeded", pr_url:$u}' > "$ARCHIVE_DIR/2026-09/dep-arch.json"
    _make_dependent "child" "dep-arch"
    MOCK_GH_STATE=MERGED run _st "_dep_gate dep-arch '$JOBS_DIR/child.json'"
    [ "$output" = "satisfied" ]
}

# ---------------------------------------------------------------------------
# _promote_ready

@test "_promote_ready: promotes a dependent to ready once all deps are satisfied and clears dep_wait" {
    make_job "dep-a" "succeeded" '.no_pr = true'
    make_job "dep-b" "succeeded" '.no_pr = true'
    make_job "child" "queued" '.depends_on = ["dep-a","dep-b"] | .dep_wait = {dep_id:"dep-a", status:"wait", reason:"dep_not_finished"}'

    run _st "_promote_ready"
    [ "$status" -eq 0 ]

    assert_job_field "child" '.state' "ready"
    assert_job_field "child" '.dep_wait // "null"' "null"
    assert_event_kind "child" "dependency_satisfied"
    run jq -c 'select(.kind=="dependency_satisfied") | .detail.dep_ids | sort' "$EVENTS_DIR/child.jsonl"
    [ "$output" = '["dep-a","dep-b"]' ]
}

@test "_promote_ready: a job with no dependencies is promoted" {
    make_job "solo" "queued"
    run _st "_promote_ready"
    assert_job_field "solo" '.state' "ready"
}

@test "_promote_ready: a running dependency keeps the dependent queued with dep_wait recorded" {
    make_job "dep-a" "running"
    _make_dependent "child" "dep-a"

    run _st "_promote_ready"
    [ "$status" -eq 0 ]

    assert_job_field "child" '.state' "queued"
    assert_job_field "child" '.dep_wait.dep_id' "dep-a"
    assert_job_field "child" '.dep_wait.status' "wait"
    assert_job_field "child" '.dep_wait.reason' "dep_not_finished"
    assert_job_field_truthy "child" '.dep_wait.checked_at'
    assert_event_kind "child" "dependency_waiting"
}

@test "_promote_ready: a succeeded dependency with an OPEN PR keeps the dependent queued (reason pr_open)" {
    _make_dep_with_pr "dep-a"
    _make_dependent "child" "dep-a"

    MOCK_GH_STATE=OPEN run _st "_promote_ready"
    [ "$status" -eq 0 ]

    assert_job_field "child" '.state' "queued"
    assert_job_field "child" '.dep_wait.status' "wait"
    assert_job_field "child" '.dep_wait.reason' "pr_open"
    assert_job_field "child" '.dep_wait.pr_url' "$PR_URL"
}

@test "_promote_ready: once the dependency's PR merges the dependent is promoted" {
    export MOTHER_DEP_PR_POLL_INTERVAL=1
    _make_dep_with_pr "dep-a"
    _make_dependent "child" "dep-a"

    MOCK_GH_STATE=OPEN run _st "_promote_ready"
    assert_job_field "child" '.state' "queued"

    sleep 2
    MOCK_GH_STATE=MERGED run _st "_promote_ready"
    assert_job_field "child" '.state' "ready"
    assert_job_field "child" '.dep_wait // "null"' "null"
    assert_event_kind "child" "dependency_satisfied"
}

@test "_promote_ready: a failed dependency leaves the dependent queued and flagged blocked, never cancelled" {
    make_job "dep-a" "failed" '.reason = "x"'
    _make_dependent "child" "dep-a"

    run _st "_promote_ready"
    [ "$status" -eq 0 ]

    assert_job_field "child" '.state' "queued"
    assert_job_field "child" '.dep_wait.status' "blocked"
    assert_job_field "child" '.dep_wait.reason' "dep_failed"
    assert_job_field "child" '.dep_wait.dep_id' "dep-a"
    assert_event_kind "child" "dependency_blocked"
    [ "$(_event_count child cancelled)" -eq 0 ]
}

@test "_promote_ready: a cancelled dependency blocks (not cancels) the dependent" {
    make_job "dep-a" "cancelled"
    _make_dependent "child" "dep-a"
    run _st "_promote_ready"
    assert_job_field "child" '.state' "queued"
    assert_job_field "child" '.dep_wait.status' "blocked"
    assert_job_field "child" '.dep_wait.reason' "dep_cancelled"
}

@test "_promote_ready: a missing dependency blocks the dependent" {
    _make_dependent "child" "ghost-dep"
    run _st "_promote_ready"
    assert_job_field "child" '.state' "queued"
    assert_job_field "child" '.dep_wait.status' "blocked"
    assert_job_field "child" '.dep_wait.reason' "dep_missing"
}

@test "_promote_ready: a PR closed unmerged blocks the dependent" {
    _make_dep_with_pr "dep-a"
    _make_dependent "child" "dep-a"
    MOCK_GH_STATE=CLOSED run _st "_promote_ready"
    assert_job_field "child" '.state' "queued"
    assert_job_field "child" '.dep_wait.status' "blocked"
    assert_job_field "child" '.dep_wait.reason' "pr_closed_unmerged"
}

@test "_promote_ready: records the FIRST non-satisfied dependency, in depends_on order" {
    make_job "dep-ok" "succeeded" '.no_pr = true'
    make_job "dep-run" "running"
    make_job "dep-bad" "failed" '.reason = "x"'
    _make_dependent "child" "dep-ok" "dep-run" "dep-bad"

    run _st "_promote_ready"
    assert_job_field "child" '.state' "queued"
    assert_job_field "child" '.dep_wait.dep_id' "dep-run"
    assert_job_field "child" '.dep_wait.status' "wait"
}

@test "_promote_ready: one unsatisfied dependency among several keeps the dependent queued" {
    make_job "dep-a" "succeeded" '.no_pr = true'
    make_job "dep-b" "queued"
    _make_dependent "child" "dep-a" "dep-b"
    run _st "_promote_ready"
    assert_job_field "child" '.state' "queued"
    assert_job_field "child" '.dep_wait.dep_id' "dep-b"
}

@test "_promote_ready: repeated passes over an unchanged wait emit exactly one dependency_waiting event" {
    make_job "dep-a" "running"
    _make_dependent "child" "dep-a"

    run _st "_promote_ready"
    run _st "_promote_ready"
    run _st "_promote_ready"

    [ "$(_event_count child dependency_waiting)" -eq 1 ]
}

@test "_promote_ready: repeated passes over an unchanged block emit exactly one dependency_blocked event" {
    make_job "dep-a" "failed" '.reason = "x"'
    _make_dependent "child" "dep-a"

    run _st "_promote_ready"
    run _st "_promote_ready"
    run _st "_promote_ready"

    [ "$(_event_count child dependency_blocked)" -eq 1 ]
}

@test "_promote_ready: a wait that escalates to a block emits a dependency_blocked event and updates dep_wait" {
    make_job "dep-a" "running"
    _make_dependent "child" "dep-a"
    run _st "_promote_ready"
    assert_job_field "child" '.dep_wait.status' "wait"

    # The dependency then fails.
    jq '.state = "failed" | .reason = "x"' "$JOBS_DIR/dep-a.json" > "$JOBS_DIR/dep-a.json.new" && mv "$JOBS_DIR/dep-a.json.new" "$JOBS_DIR/dep-a.json"
    run _st "_promote_ready"

    assert_job_field "child" '.state' "queued"
    assert_job_field "child" '.dep_wait.status' "blocked"
    assert_job_field "child" '.dep_wait.reason' "dep_failed"
    [ "$(_event_count child dependency_blocked)" -eq 1 ]
}

@test "_promote_ready: finds a dependency that has been archived" {
    mkdir -p "$ARCHIVE_DIR/2026-09"
    jq -n '{id:"dep-arch", state:"succeeded", no_pr:true}' > "$ARCHIVE_DIR/2026-09/dep-arch.json"
    _make_dependent "child" "dep-arch"
    run _st "_promote_ready"
    assert_job_field "child" '.state' "ready"
}

@test "_promote_ready: a dependency whose only record is an archived merged PR promotes the dependent" {
    mkdir -p "$ARCHIVE_DIR/2026-09"
    jq -n --arg u "$PR_URL" '{id:"dep-arch", state:"succeeded", pr_url:$u}' > "$ARCHIVE_DIR/2026-09/dep-arch.json"
    _make_dependent "child" "dep-arch"
    MOCK_GH_STATE=MERGED run _st "_promote_ready"
    assert_job_field "child" '.state' "ready"
    # The PR state is what justified promotion, so it must have been consulted.
    [ "$(_gh_call_count)" -ge 1 ]
}

@test "_promote_ready: gh being called only once across passes while the PR stays open (poll interval honoured)" {
    export MOTHER_DEP_PR_POLL_INTERVAL=3600
    _make_dep_with_pr "dep-a"
    _make_dependent "child" "dep-a"

    MOCK_GH_STATE=OPEN run _st "_promote_ready"
    MOCK_GH_STATE=OPEN run _st "_promote_ready"
    MOCK_GH_STATE=OPEN run _st "_promote_ready"

    assert_job_field "child" '.state' "queued"
    [ "$(_gh_call_count)" -eq 1 ]
}

@test "_promote_ready: after the PR merges, later passes never call gh again for it" {
    export MOTHER_DEP_PR_POLL_INTERVAL=0
    _make_dep_with_pr "dep-a"
    _make_dependent "child1" "dep-a"
    _make_dependent "child2" "dep-a"

    MOCK_GH_STATE=MERGED run _st "_promote_ready"
    assert_job_field "child1" '.state' "ready"
    assert_job_field "child2" '.state' "ready"
    local calls_after_first; calls_after_first=$(_gh_call_count)
    [ "$calls_after_first" -ge 1 ]

    make_job "child3" "queued" '.depends_on = ["dep-a"]'
    MOCK_GH_STATE=OPEN run _st "_promote_ready"
    assert_job_field "child3" '.state' "ready"
    [ "$(_gh_call_count)" -eq "$calls_after_first" ]
}

@test "_promote_ready: a gh outage leaves the dependent waiting (pr_state_unknown), not blocked" {
    _make_dep_with_pr "dep-a"
    _make_dependent "child" "dep-a"
    MOCK_GH_EXIT=1 run _st "_promote_ready"
    assert_job_field "child" '.state' "queued"
    assert_job_field "child" '.dep_wait.status' "wait"
    assert_job_field "child" '.dep_wait.reason' "pr_state_unknown"
}

@test "_promote_ready: non-queued jobs are left alone" {
    make_job "dep-a" "running"
    make_job "already" "ready" '.depends_on = ["dep-a"]'
    run _st "_promote_ready"
    assert_job_field "already" '.state' "ready"
    assert_job_field "already" '.dep_wait // "null"' "null"
}

# ---------------------------------------------------------------------------
# operator escape hatch

@test "force-start --ignore-deps: an operator can push a blocked queued dependent through" {
    make_job "dep-a" "failed" '.reason = "x"'
    _make_dependent "child" "dep-a"
    run _st "_promote_ready"
    assert_job_field "child" '.dep_wait.status' "blocked"

    run mother force-start "child" --ignore-deps --yes
    [ "$status" -eq 0 ]
    [[ "$output" =~ "bypassing dependency gates" ]]
    assert_job_field "child" '.force_start' "true"
    assert_job_field "child" '.force_ignore_deps' "true"

    # After the next promotion pass the job is dispatchable (ready).
    run _st "_promote_ready"
    assert_job_field "child" '.state' "ready"
    [ "$(_event_count child dependency_gate_bypassed)" -ge 1 ]
}

@test "force-start: plain force-start leaves a blocked dependent queued" {
    make_job "dep-a" "failed" '.reason = "x"'
    _make_dependent "child" "dep-a"
    run _st "_promote_ready"

    run mother force-start "child" --yes
    [ "$status" -eq 0 ]
    assert_job_field "child" '.force_start' "true"
    assert_job_field "child" '.force_ignore_deps // "absent"' "absent"

    run _st "_promote_ready"
    assert_job_field "child" '.state' "queued"
    assert_job_field "child" '.dep_wait.status' "blocked"
}

@test "force-start: quota override on a dependent with an unmerged dep waits, then promotes once merged" {
    export MOTHER_DEP_PR_POLL_INTERVAL=1
    _make_dep_with_pr "dep-a"
    _make_dependent "child" "dep-a"

    MOCK_GH_STATE=OPEN run mother force-start "child" --yes
    [ "$status" -eq 0 ]
    [[ "$output" =~ "quota override set; still waiting on dep-a" ]]
    assert_job_field "child" '.force_start' "true"
    assert_job_field "child" '.force_ignore_deps // "absent"' "absent"

    MOCK_GH_STATE=OPEN run _st "_promote_ready"
    assert_job_field "child" '.state' "queued"
    assert_job_field "child" '.dep_wait.status' "wait"

    sleep 2
    MOCK_GH_STATE=MERGED run _st "_promote_ready"
    assert_job_field "child" '.state' "ready"
    assert_job_field "child" '.force_start' "true"
    [ "$(_event_count child dependency_satisfied)" -ge 1 ]
    [ "$(_event_count child dependency_gate_bypassed)" -eq 0 ]
}

@test "force-start: force_ignore_deps is cleared on terminal transition" {
    make_job "child" "running" '.force_start = true | .force_ignore_deps = true'
    run _st "_job_transition child succeeded '{}'"
    [ "$status" -eq 0 ]
    assert_job_field "child" '.force_start // "absent"' "absent"
    assert_job_field "child" '.force_ignore_deps // "absent"' "absent"
}

@test "force-start: every place that clears force_start also clears force_ignore_deps" {
    # mother-run-job has its own _transition (not lib/state.sh's), so a behavioural test of one
    # does not cover the other. Guard the invariant across all binaries and libs instead.
    local root="$BATS_TEST_DIRNAME/.."
    local f bad=""
    while IFS= read -r f; do
        local n_fs n_fid
        n_fs=$(grep -c 'force_start = null' "$f" || true)
        n_fid=$(grep -c 'force_ignore_deps = null' "$f" || true)
        [ "$n_fs" -eq "$n_fid" ] || bad="$bad $f(force_start=$n_fs,ignore_deps=$n_fid)"
    done < <(grep -rl 'force_start = null' "$root/bin" "$root/lib")
    [ -z "$bad" ] || { echo "mismatch:$bad"; false; }
}

# ===========================================================================
# The dependency's work must reach the DEPENDENT's base branch
# ===========================================================================

# dep-a: succeeded, opened PR #77 (same repo as the dependents).
# Usage: _dep_merged_into <base-branch>
_dep_merged_into() {
    _make_dep_with_pr "dep-a"
    gh_fix_pr 77 MERGED "$1" "2026-09-10T12:00:00Z"
}

# Queued dependent on dep-a whose base_ref is <base_ref>.
# Usage: _child <id> [base_ref]
_child() {
    make_job "$1" "queued" ".depends_on = [\"dep-a\"] | .base_ref = \"${2-origin/main}\""
}

_gate() { _st "_dep_gate dep-a '$JOBS_DIR/$1.json'"; }

_gh_calls_matching() {
    grep -c -- "$1" "$MOTHER_ROOT/gh-calls" 2>/dev/null || true
}

_dep_cache_file() {
    echo "$RUNNER_DIR/dep-pr-cache/$(printf '%s' "$PR_URL" | shasum | cut -d' ' -f1).json"
}

# --- merged straight into the base -----------------------------------------

@test "base gate: a PR merged into the dependent's base satisfies it, with no further lookups" {
    _dep_merged_into main
    _child child

    run _gate child
    [ "$output" = "satisfied" ]
    [ "$(_gh_calls_matching 'compare/')" -eq 0 ]
    [ "$(_gh_calls_matching 'pr list')" -eq 0 ]

    run _st "_promote_ready"
    assert_job_field child '.state' "ready"
    assert_event_kind child "dependency_satisfied"
}

@test "base gate: origin/, refs/remotes/origin/ and bare spellings of base_ref name the same branch" {
    _dep_merged_into release/1.0
    _child child-a "origin/release/1.0"
    _child child-b "refs/remotes/origin/release/1.0"
    _child child-c "release/1.0"
    run _st "_promote_ready"
    assert_job_field child-a '.state' "ready"
    assert_job_field child-b '.state' "ready"
    assert_job_field child-c '.state' "ready"
}

@test "base gate: without the dependent's job file a merged PR is never reported satisfied" {
    _dep_merged_into main
    run _st "_dep_gate dep-a"
    [ "$output" = "wait:pr_state_unknown" ]
}

# --- merged somewhere else --------------------------------------------------

@test "base gate: a PR merged into another branch with no PR onwards blocks the dependent" {
    _dep_merged_into feature/x
    _child child

    run _gate child
    [ "$output" = "blocked:merged_to_other_branch" ]

    run _st "_promote_ready"
    assert_job_field child '.state' "queued"
    assert_job_field child '.dep_wait.status' "blocked"
    assert_job_field child '.dep_wait.reason' "merged_to_other_branch"
    assert_job_field child '.dep_wait.merged_into' "feature/x"
    assert_job_field child '.dep_wait.expected_base' "main"
    assert_event_kind child "dependency_blocked"
}

@test "base gate: the blocked message names the PR, both branches and both ways out" {
    _dep_merged_into feature/x
    _child child
    run _st "_promote_ready"

    local msg; msg=$(jq -r '.dep_wait.message // ""' "$JOBS_DIR/child.json")
    [[ "$msg" == *"#77"* ]]
    [[ "$msg" == *"feature/x"* ]]
    [[ "$msg" == *"main"* ]]
    [[ "$msg" == *"merg"* ]]
    [[ "$msg" == *"mother force-start child --ignore-deps"* ]]

    run mother status child
    [ "$status" -eq 0 ]
    [[ "$output" == *"$msg"* ]]
}

@test "base gate: an OPEN PR from that branch means wait, and dep_wait names both branches" {
    _dep_merged_into feature/x
    gh_fix_head feature/x 80 OPEN main
    _child child

    run _gate child
    [ "$output" = "wait:merged_to_other_branch" ]

    run _st "_promote_ready"
    assert_job_field child '.state' "queued"
    assert_job_field child '.dep_wait.status' "wait"
    assert_job_field child '.dep_wait.reason' "merged_to_other_branch"
    assert_job_field child '.dep_wait.merged_into' "feature/x"
    assert_job_field child '.dep_wait.expected_base' "main"
    local msg; msg=$(jq -r '.dep_wait.message // ""' "$JOBS_DIR/child.json")
    [[ "$msg" == *"#77"* ]]
    [[ "$msg" == *"feature/x"* ]]
    [[ "$msg" == *"main"* ]]
    assert_event_kind child "dependency_waiting"

    run mother status child
    [[ "$output" == *"$msg"* ]]
}

@test "base gate: once that onward PR squash-merges into the base the dependent is released" {
    export MOTHER_DEP_PR_POLL_INTERVAL=1
    _dep_merged_into feature/x
    gh_fix_head feature/x 80 OPEN main
    _child child
    run _st "_promote_ready"
    assert_job_field child '.state' "queued"

    # Squash merge: main does NOT contain #77's merge commit.
    gh_fix_head feature/x 80 MERGED main "2026-09-11T12:00:00Z"
    gh_fix_compare "$(gh_sha 77)" main diverged
    sleep 2
    run _st "_promote_ready"
    assert_job_field child '.state' "ready"
    assert_job_field child '.dep_wait // "null"' "null"
    assert_event_kind child "dependency_satisfied"
}

@test "base gate: an onward PR merged BEFORE the dependency landed on the branch does not count" {
    _dep_merged_into feature/x
    gh_fix_head feature/x 80 MERGED main "2026-09-09T12:00:00Z"
    _child child

    run _gate child
    [ "$output" = "blocked:merged_to_other_branch" ]
    run _st "_promote_ready"
    assert_job_field child '.state' "queued"
}

@test "base gate: an onward PR that was closed unmerged does not count" {
    _dep_merged_into feature/x
    gh_fix_head feature/x 80 CLOSED main
    _child child
    run _gate child
    [ "$output" = "blocked:merged_to_other_branch" ]
}

@test "base gate: onward PRs from forks are ignored (merged or open)" {
    _dep_merged_into feature/x
    gh_fix_head feature/x 80 MERGED main "2026-09-11T12:00:00Z" true
    gh_fix_head feature/x 81 OPEN main "2026-09-11T12:00:00Z" true
    _child child
    run _gate child
    [ "$output" = "blocked:merged_to_other_branch" ]
}

@test "base gate: a chain of two onward PRs reaching the base satisfies the dependent" {
    _dep_merged_into feature/x
    gh_fix_head feature/x 80 MERGED feature/y "2026-09-11T12:00:00Z"
    gh_fix_head feature/y 81 MERGED main "2026-09-12T12:00:00Z"
    _child child
    run _gate child
    [ "$output" = "satisfied" ]
}

@test "base gate: an open PR further down the chain means wait" {
    _dep_merged_into feature/x
    gh_fix_head feature/x 80 MERGED feature/y "2026-09-11T12:00:00Z"
    gh_fix_head feature/y 81 OPEN main
    _child child
    run _gate child
    [ "$output" = "wait:merged_to_other_branch" ]
}

@test "base gate: an onward PR whose merge commit the base contains satisfies the dependent" {
    _dep_merged_into feature/x
    gh_fix_head feature/x 80 MERGED integration "2026-09-11T12:00:00Z"
    gh_fix_compare "$(gh_sha 80)" main ahead
    _child child
    run _gate child
    [ "$output" = "satisfied" ]
}

@test "base gate: branches that merge into each other terminate and never satisfy" {
    _dep_merged_into feature/x
    gh_fix_head feature/x 80 MERGED feature/y "2026-09-11T12:00:00Z"
    gh_fix_head feature/y 81 MERGED feature/x "2026-09-12T12:00:00Z"
    _child child
    run _gate child
    [ "$output" = "blocked:merged_to_other_branch" ]
    [ "$(_gh_calls_matching 'pr list')" -le 6 ]
}

@test "base gate: a chain longer than the step limit is given up on, not followed for ever" {
    _dep_merged_into step/0
    local i
    for i in 0 1 2 3 4 5 6 7; do
        gh_fix_head "step/$i" $((80 + i)) MERGED "step/$((i + 1))" "2026-09-1${i}T13:00:00Z"
    done
    gh_fix_head "step/8" 90 MERGED main "2026-09-19T13:00:00Z"
    _child child
    run _gate child
    [[ "$output" =~ ^(wait|blocked): ]]
    [ "$(_gh_calls_matching 'pr list')" -le 6 ]
}

# --- containment ------------------------------------------------------------

@test "base gate: a base that contains the merge commit satisfies although the PR's base was another branch" {
    _dep_merged_into feature/x
    gh_fix_compare "$(gh_sha 77)" main ahead
    _child child
    run _gate child
    [ "$output" = "satisfied" ]
}

@test "base gate: compare status identical counts as contained" {
    _dep_merged_into feature/x
    gh_fix_compare "$(gh_sha 77)" main identical
    _child child
    run _gate child
    [ "$output" = "satisfied" ]
}

@test "base gate: compare behind is not contained" {
    _dep_merged_into feature/x
    gh_fix_compare "$(gh_sha 77)" main behind
    _child child
    run _gate child
    [ "$output" = "blocked:merged_to_other_branch" ]
}

@test "base gate: a compare 404 means not contained (a real answer, not an unknown)" {
    _dep_merged_into feature/x
    gh_fix_compare "$(gh_sha 77)" main 404
    _child child
    run _gate child
    [ "$output" = "blocked:merged_to_other_branch" ]
}

@test "base gate: a base branch with a slash is url-encoded in the compare call" {
    _dep_merged_into feature/x
    gh_fix_compare "$(gh_sha 77)" release/2.0 ahead
    _child child "origin/release/2.0"
    run _gate child
    [ "$output" = "satisfied" ]
    grep -qF "repos/Carefeed/test/compare/$(gh_sha 77)...release%2F2.0" "$MOTHER_ROOT/gh-calls"
}

@test "base gate: two dependents of one PR with different bases get different answers" {
    _dep_merged_into feature/x
    _child child-main "origin/main"
    _child child-x "origin/feature/x"

    run _st "_promote_ready"
    run _st "_promote_ready"

    assert_job_field child-x '.state' "ready"
    assert_job_field child-main '.state' "queued"
    assert_job_field child-main '.dep_wait.reason' "merged_to_other_branch"
}

# --- the PR cache -----------------------------------------------------------

@test "_dep_pr_merge_state: the cache records base, merge sha and merge time" {
    gh_fix_pr 77 MERGED main "2026-09-10T12:00:00Z"
    run _st "_dep_pr_merge_state '$PR_URL'"
    [ "$output" = "merged" ]
    local c; c=$(_dep_cache_file)
    [ "$(jq -r '.state' "$c")" = "merged" ]
    [ "$(jq -r '.base' "$c")" = "main" ]
    [ "$(jq -r '.merge_sha' "$c")" = "$(gh_sha 77)" ]
    [ "$(jq -r '.merged_at' "$c")" = "2026-09-10T12:00:00Z" ]
    [ -n "$(jq -r '.checked_at // ""' "$c")" ]
}

@test "_dep_pr_merge_state: a MERGED answer without a base is unknown, not merged" {
    MOCK_GH_STATE=MERGED MOCK_GH_BASE="" run _st "_dep_pr_merge_state '$PR_URL'"
    [ "$output" = "unknown" ]
}

@test "_dep_pr_merge_state: an old cache record saying merged with no base is asked again at once" {
    mkdir -p "$RUNNER_DIR/dep-pr-cache"
    jq -nc --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{state: "merged", checked_at: $t}' > "$(_dep_cache_file)"
    MOCK_GH_STATE=OPEN run _st "_dep_pr_merge_state '$PR_URL'"
    [ "$output" = "open" ]
    [ "$(_gh_call_count)" -eq 1 ]
}

@test "base gate: an old merged cache record never releases a dependent on its own word" {
    mkdir -p "$RUNNER_DIR/dep-pr-cache"
    jq -nc --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{state: "merged", checked_at: $t}' > "$(_dep_cache_file)"
    _dep_merged_into feature/x
    _child child
    run _st "_promote_ready"
    assert_job_field child '.state' "queued"
    assert_job_field child '.dep_wait.reason' "merged_to_other_branch"
}

# --- gh failing at any step -------------------------------------------------

# The child stays queued, waiting, with pr_state_unknown: never released, never blocked.
_assert_unknown() {
    run _gate "$1"
    [ "$output" = "wait:pr_state_unknown" ]
    run _st "_promote_ready"
    assert_job_field "$1" '.state' "queued"
    assert_job_field "$1" '.dep_wait.status' "wait"
    assert_job_field "$1" '.dep_wait.reason' "pr_state_unknown"
}

@test "base gate: gh pr view failing is pr_state_unknown" {
    export MOCK_GH_FAIL=view
    _dep_merged_into main
    _child child
    _assert_unknown child
}

@test "base gate: gh compare failing (not a 404) is pr_state_unknown" {
    export MOCK_GH_FAIL=compare
    _dep_merged_into feature/x
    _child child
    _assert_unknown child
}

@test "base gate: gh pr list failing is pr_state_unknown" {
    export MOCK_GH_FAIL=list
    _dep_merged_into feature/x
    _child child
    _assert_unknown child
}

@test "base gate: failing to learn the default branch is pr_state_unknown" {
    export MOCK_GH_FAIL=repo
    _dep_merged_into main
    _child child "HEAD"
    _assert_unknown child
}

@test "base gate: a failed lookup is retried after the poll interval and can then succeed" {
    export MOTHER_DEP_PR_POLL_INTERVAL=1
    _dep_merged_into feature/x
    gh_fix_compare "$(gh_sha 77)" main ahead
    _child child
    MOCK_GH_FAIL="compare list" run _st "_promote_ready"
    assert_job_field child '.state' "queued"
    sleep 2
    run _st "_promote_ready"
    assert_job_field child '.state' "ready"
}

# --- gh call economy --------------------------------------------------------

@test "base gate: once the base is reached through a chain, later passes make no gh call" {
    export MOTHER_DEP_PR_POLL_INTERVAL=0
    _dep_merged_into feature/x
    gh_fix_head feature/x 80 MERGED main "2026-09-11T12:00:00Z"
    _child child-1
    run _st "_promote_ready"
    assert_job_field child-1 '.state' "ready"
    local before; before=$(_gh_call_count)

    _child child-2
    run _st "_promote_ready"
    assert_job_field child-2 '.state' "ready"
    [ "$(_gh_call_count)" -eq "$before" ]
}

@test "base gate: while unmet, repeated passes make no new gh calls within the poll interval" {
    export MOTHER_DEP_PR_POLL_INTERVAL=3600
    _dep_merged_into feature/x
    gh_fix_head feature/x 80 OPEN main
    _child child
    run _st "_promote_ready"
    assert_job_field child '.dep_wait.reason' "merged_to_other_branch"
    local first; first=$(_gh_call_count)
    run _st "_promote_ready"
    run _st "_promote_ready"
    [ "$(_gh_call_count)" -eq "$first" ]
    [ "$(_event_count child dependency_waiting)" -eq 1 ]
}

# --- default branch cases ---------------------------------------------------

# dep-a lives in ANOTHER repo; its PR #9 merged into <base>. Default branch there: trunk.
_other_repo_dep() {
    make_job "dep-a" "succeeded" ".repo = \"otherrepo\" | .repo_path = \"/tmp/otherrepo\" | .pr_url = \"$(gh_url 9 Carefeed/other)\""
    gh_fix_default Carefeed/other trunk
    gh_fix_pr 9 MERGED "$1" "2026-09-10T12:00:00Z" Carefeed/other
}

@test "base gate: a dependency in another repo is met when it reached that repo's default branch" {
    _other_repo_dep trunk
    _child child
    run _gate child
    [ "$output" = "satisfied" ]
}

@test "base gate: a dependency in another repo that only reached a non-default branch is not met" {
    # "main" is the dependent's base name, but means nothing in the other repo.
    _other_repo_dep main
    _child child
    run _gate child
    [ "$output" = "blocked:merged_to_other_branch" ]
    run _st "_promote_ready"
    assert_job_field child '.dep_wait.expected_base' "trunk"
}

@test "base gate: a dependent with base HEAD, empty or a bare sha is gated on the repo's default branch" {
    export MOCK_GH_DEFAULT_BRANCH=develop
    _dep_merged_into develop
    _child child-head "HEAD"
    _child child-empty ""
    _child child-sha "0123456789abcdef0123456789abcdef01234567"
    run _st "_promote_ready"
    assert_job_field child-head '.state' "ready"
    assert_job_field child-empty '.state' "ready"
    assert_job_field child-sha '.state' "ready"
}

# --- dependencies with no PR -------------------------------------------------

@test "base gate: no_pr and local-deliverable dependencies are satisfied with no gh call, whatever the base" {
    make_job "dep-np" "succeeded" '.no_pr = true'
    make_job "dep-local" "succeeded" '.deliverable = "local"'
    make_job "child" "queued" '.depends_on = ["dep-np","dep-local"] | .base_ref = "origin/release/9"'
    run _st "_promote_ready"
    assert_job_field child '.state' "ready"
    [ "$(_gh_call_count)" -eq 0 ]
}

# --- force-start reports what is still unmet ---------------------------------

@test "force-start: a dependency merged into the dependent's base is not reported as unmet" {
    _dep_merged_into main
    _child child
    run mother force-start child --yes
    [ "$status" -eq 0 ]
    [[ "$output" != *"still waiting on"* ]]
}

@test "force-start: a dependency merged into another branch is reported as unmet" {
    _dep_merged_into feature/x
    _child child
    run mother force-start child --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"still waiting on dep-a"*"merged_to_other_branch"* ]]
}

# ===========================================================================
# retry / escalate / route-failure never skip the dependency gate
# ===========================================================================

# A failed job depending on dep-a.
_failed_child() {
    make_job "job-r" "failed" ".depends_on = [\"dep-a\"] | .failure_reason = \"${1:-unspecified}\""
}

@test "retry: a job with a succeeded-but-unmerged dependency is queued, and stays queued" {
    _make_dep_with_pr "dep-a"
    gh_fix_pr 77 OPEN main
    _failed_child

    run mother retry job-r --yes
    [ "$status" -eq 0 ]
    assert_job_field job-r '.state' "queued"
    assert_job_field job-r '.retry_count' "1"

    run _st "_promote_ready"
    assert_job_field job-r '.state' "queued"
    assert_job_field job-r '.dep_wait.reason' "pr_open"
}

@test "retry: a job whose dependency is met goes to queued and the gate releases it" {
    _dep_merged_into main
    _failed_child

    run mother retry job-r --yes
    [ "$status" -eq 0 ]
    assert_job_field job-r '.state' "queued"
    run _st "_promote_ready"
    assert_job_field job-r '.state' "ready"
}

@test "retry: a job with no dependencies goes straight to ready" {
    make_job "job-r" "failed"
    run mother retry job-r --yes
    [ "$status" -eq 0 ]
    assert_job_field job-r '.state' "ready"
}

@test "escalate: a job with a dependency is queued for the gate to decide" {
    _make_dep_with_pr "dep-a"
    gh_fix_pr 77 OPEN main
    _failed_child

    run mother escalate job-r --yes
    [ "$status" -eq 0 ]
    assert_job_field job-r '.state' "queued"
    assert_job_field job-r '.current_tier' "tier_1"
    assert_job_field job-r '.escalation_count' "1"
    run _st "_promote_ready"
    assert_job_field job-r '.state' "queued"
}

@test "escalate: a job with no dependencies goes straight to ready" {
    make_job "job-r" "failed"
    run mother escalate job-r --yes
    [ "$status" -eq 0 ]
    assert_job_field job-r '.state' "ready"
}

@test "route-failure retry_once: a job with a finished dependency goes to queued" {
    _make_dep_with_pr "dep-a"
    gh_fix_pr 77 OPEN main
    _failed_child worktree_create_failed

    run mother route-failure job-r
    [ "$status" -eq 0 ]
    assert_job_field job-r '.state' "queued"
    assert_job_field job-r '.auto_retry_count' "1"
    run _st "_promote_ready"
    assert_job_field job-r '.state' "queued"
}

@test "route-failure retry_once: a job with no dependencies goes to ready" {
    make_job "job-r" "failed" '.failure_reason = "worktree_create_failed"'
    run mother route-failure job-r
    [ "$status" -eq 0 ]
    assert_job_field job-r '.state' "ready"
}

@test "route-failure backoff: queued with its back-off fields, which survive the gate releasing it" {
    _dep_merged_into main
    _failed_child rate_limited

    run mother route-failure job-r
    [ "$status" -eq 0 ]
    assert_job_field job-r '.state' "queued"
    assert_job_field job-r '.backoff_count' "1"
    local nb first
    nb=$(jq -r '.not_before' "$JOBS_DIR/job-r.json")
    first=$(jq -r '.backoff_first_at' "$JOBS_DIR/job-r.json")
    [ "$nb" != "null" ]

    run _st "_promote_ready"
    assert_job_field job-r '.state' "ready"
    assert_job_field job-r '.not_before' "$nb"
    assert_job_field job-r '.backoff_first_at' "$first"
    assert_job_field job-r '.backoff_count' "1"
}

# ---------------------------------------------------------------------------
# edge cases of the base gate

@test "base gate: a dependent stacked on the dependency's own branch is released once it merges" {
    make_job dep-a succeeded ".pr_url = \"$(gh_url 90)\" | .branch = \"feat/a\""
    make_job child queued '.depends_on = ["dep-a"] | .base_ref = "origin/feat/a"'
    gh_fix_pr 90 MERGED main

    run _st "_promote_ready"
    assert_job_field child '.state' "ready"
}

@test "base gate: many later PRs from one branch cost one pr list for it and a bounded number of calls" {
    make_job dep-a succeeded ".pr_url = \"$(gh_url 91)\""
    make_job child queued '.depends_on = ["dep-a"] | .base_ref = "origin/feat/epic"'
    gh_fix_pr 91 MERGED main "2026-09-10T12:00:00Z"
    local n
    for n in $(seq 200 224); do
        gh_fix_head main "$n" MERGED production "2026-09-12T12:00:00Z"
    done

    run _st "_promote_ready"
    assert_job_field child '.dep_wait.reason' "merged_to_other_branch"
    [ "$(grep -c '^pr list .*--head production ' "$MOTHER_ROOT/gh-calls")" -eq 1 ]
    [ "$(_gh_call_count)" -le 15 ]
}
