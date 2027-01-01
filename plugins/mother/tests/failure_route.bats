#!/usr/bin/env bats
# failure_route.bats — failed jobs are routed by WHY they failed, not blindly
# escalated up the model-tier ladder.
#
# Escalating to a bigger model is the right answer to "the worker tried and
# couldn't". It is the wrong answer to a PR that already exists (job
# 20260910T130607Z-773bf2c4), a dependency whose PR isn't merged yet (job
# 20260902T183748Z-4779f4b6), a rework that never pushed, or an infra hiccup —
# each of those burned model tiers (and money) for nothing.
#
# Contract:
#   lib/failure-route.sh   mother_failure_class <reason>  (pure, prints the class)
#   mother route-failure <id>   (internal CLI, called by mother-runner for each
#                                failed job; exits 0 in every handled case;
#                                requires state == failed)
#
# A "hold" is an operator handoff, not a failure: state=awaiting,
# activity=operator_hold, paused_reason=operator_hold, with a concrete
# question — so teardown never reaps the worktree that holds the work.
#
# gh is mocked via tests/gh_mock.bash. Everything here is expected to FAIL
# until the feature exists.

load 'test_helper'
load 'gh_mock'

setup() {
    setup_mother_env
    export MOTHER_ESCALATION_ENABLED=1
    unset MOTHER_RECONCILE_ENABLED
    export MOTHER_POSTURE_ENABLED=0
    gh_mock_install
}

teardown() {
    teardown_mother_env
}

# ---------------------------------------------------------------------------
# Fixtures & helpers
# ---------------------------------------------------------------------------

# A failed job with a recorded failure_reason and nothing adoptable on GitHub
# (work_dir doesn't exist, so PR detection finds nothing).
# Usage: _fr_make_job <id> <failure_reason> [extra-jq-filter]
_fr_make_job() {
    local id="$1" reason="$2" extra="${3:-.}"
    make_job "$id" "failed" '
        .failure_reason = "'"$reason"'"
        | .branch = "feature/'"$id"'"
        | .base_ref = "main"
        | .repo_path = "/nonexistent/fr-'"$id"'"
        | .work_dir = "/nonexistent/fr-'"$id"'"
        | .finished_at = "2026-09-01T00:00:00Z"
        | ('"$extra"')'
}

# Append an event line to a job's log, in order.
# Usage: _fr_add_event <id> <kind> [detail-json]
_fr_add_event() {
    local id="$1" kind="$2" detail="${3:-\{\}}"
    jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg k "$kind" --argjson d "$detail" \
        '{ts: $ts, kind: $k, detail: $d}' >> "$EVENTS_DIR/$id.jsonl"
}

# Most recent event of <kind>'s detail as compact JSON ('' if none).
_fr_ev() {
    [ -f "$EVENTS_DIR/$1.jsonl" ] || { echo ""; return 0; }
    jq -c --arg k "$2" 'select(.kind==$k) | .detail' "$EVENTS_DIR/$1.jsonl" | tail -1
}

_fr_ev_count() {
    local n
    n=$(grep -c "\"kind\":\"$2\"" "$EVENTS_DIR/$1.jsonl" 2>/dev/null || true)
    echo "${n:-0}"
}

_fr_line_of() {
    grep -n "\"kind\":\"$2\"" "$EVENTS_DIR/$1.jsonl" | head -1 | cut -d: -f1
}

# A repo + failed job shaped like 20260910T130607Z-773bf2c4: the worker built
# on top of an existing PR's branch (base_ref == that PR's head branch) and
# pushed HEAD there; GitHub says that open PR contains HEAD.
# Usage: _fr_make_adoptable_job <id> <failure_reason> [extra-jq-filter]
# Sets FR_PR_URL.
_fr_make_adoptable_job() {
    local id="$1" reason="$2" extra="${3:-.}"
    local repo="$MOTHER_ROOT/fr-repo-$id"
    FR_PR_URL="https://github.com/thehammer/mother/pull/7$(printf '%02d' $((RANDOM % 100)))"
    git init -q "$repo"
    git -C "$repo" config user.email "test@test.com"
    git -C "$repo" config user.name "Test"
    git -C "$repo" commit -q --allow-empty -m init
    git -C "$repo" branch -M main
    git -C "$repo" remote add origin "https://github.com/thehammer/mother.git"
    git -C "$repo" branch pr-head
    git -C "$repo" checkout -q -b "feature/$id" pr-head
    git -C "$repo" commit -q --allow-empty -m "worker commit on top of the PR branch"
    local head; head=$(git -C "$repo" rev-parse HEAD)
    gh_mock_set_commit_pulls "$head" "$FR_PR_URL" open
    gh_mock_set_pr "$FR_PR_URL" OPEN "pr-head" "$head"
    _fr_make_job "$id" "$reason" \
        '.work_dir = "'"$repo"'" | .repo_path = "'"$repo"'" | .base_ref = "pr-head" | ('"$extra"')'
}

# Assert a job is held for the operator with the given reasons.
# Usage: _fr_assert_held <id> <failure_reason> <sub_reason>
_fr_assert_held() {
    local id="$1" reason="$2" sub="$3"
    assert_job_field "$id" '.state' "awaiting"
    assert_job_field "$id" '.activity' "operator_hold"
    assert_job_field "$id" '.paused_reason' "operator_hold"
    assert_job_field_truthy "$id" '.paused_at'
    assert_job_field "$id" '.operator_hold.failure_reason' "$reason"
    assert_job_field "$id" '.operator_hold.sub_reason' "$sub"
    assert_job_field_truthy "$id" '.operator_hold.held_at'
    jq -e '.operator_hold.detail | type == "object"' "$JOBS_DIR/$id.json" >/dev/null

    # The question is actionable: it names the job and offers concrete commands.
    local q; q=$(jq -r '.question // ""' "$JOBS_DIR/$id.json")
    [[ "$q" == *"$id"* ]]
    [[ "$q" =~ mother\ (resume|reconcile|retry|cancel) ]]

    local h; h=$(_fr_ev "$id" held_for_operator)
    [ "$(printf '%s' "$h" | jq -r '.failure_reason')" = "$reason" ]
    [ "$(printf '%s' "$h" | jq -r '.sub_reason')" = "$sub" ]
    printf '%s' "$h" | jq -e 'has("detail")' >/dev/null

    local a; a=$(_fr_ev "$id" awaiting_input)
    [ "$(printf '%s' "$a" | jq -r '.paused_reason')" = "operator_hold" ]
    [ "$(printf '%s' "$a" | jq -r '.question')" = "$q" ]

    local r; r=$(_fr_ev "$id" failure_routed)
    [ "$(printf '%s' "$r" | jq -r '.action')" = "held" ]
    [ "$(printf '%s' "$r" | jq -r '.sub_reason')" = "$sub" ]

    # A hold is never an escalation.
    [ "$(_fr_ev_count "$id" escalated)" = "0" ]
}

# ===========================================================================
# mother_failure_class — the reason -> class table
# ===========================================================================

_fr_class() {
    bash -uc 'source "$1" && mother_failure_class "$2"' _ "$_LIB_DIR/failure-route.sh" "$1" 2>/dev/null
}

@test "mother_failure_class: no_pr_no_push -> reconcile_then_hold" {
    run _fr_class no_pr_no_push
    [ "$output" = "reconcile_then_hold" ]
}

@test "mother_failure_class: rework_no_new_commit, branch_create_failed, checkout_failed -> hold" {
    local r
    for r in rework_no_new_commit branch_create_failed checkout_failed; do
        run _fr_class "$r"
        if [ "$output" != "hold" ]; then echo "$r -> '$output'" >&2; return 1; fi
    done
}

@test "mother_failure_class: worktree_create_failed, runner_died_early, unspecified and empty -> retry_once" {
    local r
    for r in worktree_create_failed runner_died_early unspecified ""; do
        run _fr_class "$r"
        if [ "$output" != "retry_once" ]; then echo "'$r' -> '$output'" >&2; return 1; fi
    done
}

@test "mother_failure_class: any other reason (max_turns, api_error, unknown...) -> escalate" {
    local r
    for r in max_turns api_error execution_error runner_died idle_timeout claude_exit_nonzero some_reason_nobody_has_heard_of; do
        run _fr_class "$r"
        if [ "$output" != "escalate" ]; then echo "$r -> '$output'" >&2; return 1; fi
    done
}

@test "mother_failure_class: rate_limited and api_overloaded -> backoff (wait and retry the same tier)" {
    local r
    for r in rate_limited api_overloaded; do
        run _fr_class "$r"
        if [ "$output" != "backoff" ]; then echo "$r -> '$output'" >&2; return 1; fi
    done
}

@test "mother_failure_class: billing and auth_error -> hold (a bigger model cannot fix the account)" {
    local r
    for r in billing auth_error; do
        run _fr_class "$r"
        if [ "$output" != "hold" ]; then echo "$r -> '$output'" >&2; return 1; fi
    done
}

@test "mother_failure_class: api_error stays escalate next to the new classes" {
    run _fr_class api_error
    [ "$output" = "escalate" ]
}

@test "mother_failure_class: MOTHER_BACKOFF_ENABLED=0 sends rate_limited, api_overloaded, billing and auth_error back to escalate (old routing)" {
    local r
    for r in rate_limited api_overloaded billing auth_error; do
        MOTHER_BACKOFF_ENABLED=0 run _fr_class "$r"
        if [ "$output" != "escalate" ]; then echo "$r -> '$output'" >&2; return 1; fi
    done
}

# ===========================================================================
# reconcile_then_hold  (no_pr_no_push)
# ===========================================================================

@test "regression 773bf2c4: no_pr_no_push whose work sits on an existing PR is reconciled — succeeded, never escalated" {
    _fr_make_adoptable_job "fr-773" "no_pr_no_push" '.current_tier = "tier_1" | .escalation_count = 1'

    run mother route-failure "fr-773"
    [ "$status" -eq 0 ]

    assert_job_field "fr-773" '.state' "succeeded"
    assert_job_field "fr-773" '.pr_url' "$FR_PR_URL"
    assert_job_field "fr-773" '.current_tier' "tier_1"
    assert_job_field "fr-773" '.escalation_count' "1"

    [ "$(_fr_ev_count fr-773 escalated)" = "0" ]
    assert_event_kind "fr-773" "reconciled"
    assert_event_kind "fr-773" "failure_routed"
    [ "$(_fr_ev fr-773 failure_routed | jq -r '.action')" = "reconciled" ]
    [ "$(_fr_line_of fr-773 reconciled)" -lt "$(_fr_line_of fr-773 failure_routed)" ]
}

@test "regression 4779f4b6: no_pr_no_push with nothing to reconcile and an UNMERGED dependency is held, not escalated" {
    make_job "fr-4779-dep" "succeeded" '.pr_url = "https://github.com/thehammer/mother/pull/810"'
    gh_mock_set_pr "https://github.com/thehammer/mother/pull/810" OPEN "feature/fr-4779-dep"
    _fr_make_job "fr-4779" "no_pr_no_push" '.depends_on = ["fr-4779-dep"]'

    run mother route-failure "fr-4779"
    [ "$status" -eq 0 ]

    _fr_assert_held "fr-4779" "no_pr_no_push" "unmerged_dependency"
    assert_job_field "fr-4779" '.operator_hold.detail.dependencies[0].job_id' "fr-4779-dep"
    assert_job_field "fr-4779" '.operator_hold.detail.dependencies[0].pr_url' "https://github.com/thehammer/mother/pull/810"
    assert_job_field "fr-4779" '.operator_hold.detail.dependencies[0].pr_state' "OPEN"
    assert_job_field "fr-4779" '.escalation_count' "0"
    assert_job_field "fr-4779" '.current_tier' "tier_0"
    [ "$(_fr_ev_count fr-4779 reconciled)" = "0" ]
}

@test "unmerged_dependency: a dependency whose PR state cannot be determined (gh fails) counts as unmerged (UNKNOWN)" {
    make_job "fr-unk-dep" "succeeded" '.pr_url = "https://github.com/thehammer/mother/pull/811"'
    # No gh fixture registered for that URL -> the mock's `gh pr view` fails.
    _fr_make_job "fr-unk" "no_pr_no_push" '.depends_on = ["fr-unk-dep"]'

    run mother route-failure "fr-unk"
    [ "$status" -eq 0 ]

    _fr_assert_held "fr-unk" "no_pr_no_push" "unmerged_dependency"
    assert_job_field "fr-unk" '.operator_hold.detail.dependencies[0].pr_state' "UNKNOWN"
}

@test "unmerged_dependency: an ARCHIVED dependency is found and checked too" {
    mkdir -p "$ARCHIVE_DIR/2026-09"
    make_job "fr-arch-dep" "succeeded" '.pr_url = "https://github.com/thehammer/mother/pull/812"'
    mv "$JOBS_DIR/fr-arch-dep.json" "$ARCHIVE_DIR/2026-09/fr-arch-dep.json"
    gh_mock_set_pr "https://github.com/thehammer/mother/pull/812" OPEN "feature/fr-arch-dep"
    _fr_make_job "fr-arch" "no_pr_no_push" '.depends_on = ["fr-arch-dep"]'

    run mother route-failure "fr-arch"
    [ "$status" -eq 0 ]

    _fr_assert_held "fr-arch" "no_pr_no_push" "unmerged_dependency"
    assert_job_field "fr-arch" '.operator_hold.detail.dependencies[0].job_id' "fr-arch-dep"
}

@test "no_pr_no_push with a dependency whose PR IS merged is held as nothing_to_reconcile, not unmerged_dependency" {
    make_job "fr-merged-dep" "succeeded" '.pr_url = "https://github.com/thehammer/mother/pull/813"'
    gh_mock_set_pr "https://github.com/thehammer/mother/pull/813" MERGED "feature/fr-merged-dep"
    _fr_make_job "fr-merged" "no_pr_no_push" '.depends_on = ["fr-merged-dep"]'

    run mother route-failure "fr-merged"
    [ "$status" -eq 0 ]

    _fr_assert_held "fr-merged" "no_pr_no_push" "nothing_to_reconcile"
}

@test "unmerged_dependency: a dependency PR merged into a branch other than the job's base is unmerged (MERGED_ELSEWHERE)" {
    local url="https://github.com/thehammer/mother/pull/814"
    make_job "fr-else-dep" "succeeded" ".pr_url = \"$url\""
    gh_mock_set_pr "$url" MERGED "feature/fr-else-dep"
    gh_mock_set_pr_base "$url" "feature/x"
    _fr_make_job "fr-else" "no_pr_no_push" '.depends_on = ["fr-else-dep"]'

    run mother route-failure "fr-else"
    [ "$status" -eq 0 ]

    _fr_assert_held "fr-else" "no_pr_no_push" "unmerged_dependency"
    assert_job_field "fr-else" '.operator_hold.detail.dependencies[0].job_id' "fr-else-dep"
    assert_job_field "fr-else" '.operator_hold.detail.dependencies[0].pr_url' "$url"
    assert_job_field "fr-else" '.operator_hold.detail.dependencies[0].pr_state' "MERGED_ELSEWHERE"
}

@test "no_pr_no_push with nothing to reconcile and no dependencies is held as nothing_to_reconcile" {
    _fr_make_job "fr-nothing" "no_pr_no_push"

    run mother route-failure "fr-nothing"
    [ "$status" -eq 0 ]

    _fr_assert_held "fr-nothing" "no_pr_no_push" "nothing_to_reconcile"
    assert_job_field "fr-nothing" '.escalation_count' "0"
    assert_job_field "fr-nothing" '.current_tier' "tier_0"
}

@test "no_pr_no_push with MOTHER_RECONCILE_ENABLED=0 skips reconciliation and holds even when a PR is adoptable" {
    _fr_make_adoptable_job "fr-norec" "no_pr_no_push"
    export MOTHER_RECONCILE_ENABLED=0

    run mother route-failure "fr-norec"
    [ "$status" -eq 0 ]

    _fr_assert_held "fr-norec" "no_pr_no_push" "nothing_to_reconcile"
    [ "$(_fr_ev_count fr-norec reconciled)" = "0" ]
}

# ===========================================================================
# hold  (rework_no_new_commit, branch_create_failed, checkout_failed)
# ===========================================================================

@test "rework_no_new_commit is held immediately and reconcile is NOT attempted (even when a PR is adoptable)" {
    # An adoptable PR exists — a reconcile attempt would happily adopt it and
    # bless a rework that never pushed anything.
    _fr_make_adoptable_job "fr-rework" "rework_no_new_commit" \
        '.pr_url = "https://github.com/thehammer/mother/pull/820"'

    run mother route-failure "fr-rework"
    [ "$status" -eq 0 ]

    _fr_assert_held "fr-rework" "rework_no_new_commit" "rework_no_new_commit"
    assert_job_field "fr-rework" '.state' "awaiting"
    [ "$(_fr_ev_count fr-rework reconciled)" = "0" ]
    # No PR detection queries at all.
    run bash -c "grep -Ec '^(pr list|api )' '$MOTHER_ROOT/mock-gh-calls'; true"
    [ "$output" = "0" ]
    # The PR pointer is preserved for the operator.
    assert_job_field "fr-rework" '.pr_url' "https://github.com/thehammer/mother/pull/820"
}

@test "branch_create_failed and checkout_failed are held immediately without a retry" {
    local reason
    for reason in branch_create_failed checkout_failed; do
        _fr_make_job "fr-hold-$reason" "$reason"

        run mother route-failure "fr-hold-$reason"
        [ "$status" -eq 0 ]

        _fr_assert_held "fr-hold-$reason" "$reason" "$reason"
        assert_job_field "fr-hold-$reason" '.auto_retry_count // 0' "0"
        assert_job_field "fr-hold-$reason" '.escalation_count' "0"
    done
}

# ===========================================================================
# retry_once  (worktree_create_failed, runner_died_early, unspecified)
# ===========================================================================

_fr_make_retryable() {
    local id="$1" reason="$2" extra="${3:-.}"
    _fr_make_job "$id" "$reason" '
        .current_tier = "tier_2"
        | .escalation_count = 1
        | .adherence_attempts = 1
        | .adherence_status = "failed_first"
        | .activity = "cody_rework"
        | .pr_url = "https://github.com/thehammer/mother/pull/830"
        | .worker_pid = 4242
        | .cancel_requested = true
        | .pause_requested = true
        | .final_result_at = "2026-09-01T00:00:00Z"
        | ('"$extra"')'
}

@test "worktree_create_failed gets ONE as-is retry: back to ready, auto_retry_count=1, no tier bump, adherence state untouched" {
    _fr_make_retryable "fr-retry" "worktree_create_failed"

    run mother route-failure "fr-retry"
    [ "$status" -eq 0 ]

    assert_job_field "fr-retry" '.state' "ready"
    assert_job_field "fr-retry" '.auto_retry_count' "1"
    assert_job_field "fr-retry" '.finished_at' "null"
    assert_job_field "fr-retry" '.worker_pid' "null"
    assert_job_field "fr-retry" '.cancel_requested' "null"
    assert_job_field "fr-retry" '.pause_requested' "null"
    assert_job_field "fr-retry" '.final_result_at' "null"

    # As-is: nothing about routing or adherence moves.
    assert_job_field "fr-retry" '.current_tier' "tier_2"
    assert_job_field "fr-retry" '.escalation_count' "1"
    assert_job_field "fr-retry" '.adherence_attempts' "1"
    assert_job_field "fr-retry" '.adherence_status' "failed_first"
    assert_job_field "fr-retry" '.activity' "cody_rework"
    assert_job_field "fr-retry" '.pr_url' "https://github.com/thehammer/mother/pull/830"

    local r; r=$(_fr_ev "fr-retry" failure_routed)
    [ "$(printf '%s' "$r" | jq -r '.action')" = "retried_as_is" ]
    [ "$(printf '%s' "$r" | jq -r '.auto_retry_count')" = "1" ]
    [ "$(_fr_ev_count fr-retry escalated)" = "0" ]
}

@test "a retried job that fails the same way again is held as retry_exhausted (worktree_create_failed, runner_died_early, unspecified)" {
    local reason
    for reason in worktree_create_failed runner_died_early unspecified; do
        local id="fr-exhaust-$reason"
        _fr_make_retryable "$id" "$reason"

        run mother route-failure "$id"
        assert_job_field "$id" '.state' "ready"

        # The retry failed for the same reason.
        jq '.state = "failed"' "$JOBS_DIR/$id.json" > "$JOBS_DIR/$id.json.new" && mv "$JOBS_DIR/$id.json.new" "$JOBS_DIR/$id.json"
        run mother route-failure "$id"
        [ "$status" -eq 0 ]

        _fr_assert_held "$id" "$reason" "retry_exhausted"
        assert_job_field "$id" '.auto_retry_count' "1"
        assert_job_field "$id" '.current_tier' "tier_2"
        assert_job_field "$id" '.escalation_count' "1"
    done
}

@test "a failed job with no recorded failure_reason at all is treated as unspecified: one as-is retry" {
    make_job "fr-noreason" "failed" '.branch = "feature/fr-noreason"'

    run mother route-failure "fr-noreason"
    [ "$status" -eq 0 ]

    assert_job_field "fr-noreason" '.state' "ready"
    assert_job_field "fr-noreason" '.auto_retry_count' "1"
    assert_job_field "fr-noreason" '.current_tier' "tier_0"
}

@test "an as-is retry goes to queued (not ready) when a dependency has not succeeded" {
    make_job "fr-q-dep" "running"
    _fr_make_job "fr-q" "worktree_create_failed" '.depends_on = ["fr-q-dep"]'

    run mother route-failure "fr-q"
    [ "$status" -eq 0 ]

    assert_job_field "fr-q" '.state' "queued"
    assert_job_field "fr-q" '.auto_retry_count' "1"
}

@test "an as-is retry replays the operator answer the failed run consumed at spawn" {
    _fr_make_job "fr-replay" "runner_died_early"
    _fr_add_event "fr-replay" "running" '{}'
    _fr_add_event "fr-replay" "resumed_from_input" '{"question":"Which schema?","answer":"Use the v2 schema."}'
    _fr_add_event "fr-replay" "failed" '{"reason":"runner_died_early"}'

    run mother route-failure "fr-replay"
    [ "$status" -eq 0 ]

    assert_job_field "fr-replay" '.state' "ready"
    assert_job_field "fr-replay" '.pending_answer' "Use the v2 schema."
    assert_job_field "fr-replay" '.question' "Which schema?"
}

@test "an as-is retry does NOT replay an answer consumed by an EARLIER run" {
    _fr_make_job "fr-noreplay" "runner_died_early"
    _fr_add_event "fr-noreplay" "resumed_from_input" '{"question":"Old question","answer":"Old answer"}'
    _fr_add_event "fr-noreplay" "started" '{}'
    _fr_add_event "fr-noreplay" "failed" '{"reason":"runner_died_early"}'

    run mother route-failure "fr-noreplay"
    [ "$status" -eq 0 ]

    assert_job_field "fr-noreplay" '.state' "ready"
    assert_job_field "fr-noreplay" '.pending_answer' "null"
}

# ===========================================================================
# escalate  (everything else)
# ===========================================================================

@test "a genuine failure (max_turns) with escalation budget left is escalated one tier" {
    _fr_make_job "fr-esc" "max_turns"

    run mother route-failure "fr-esc"
    [ "$status" -eq 0 ]

    assert_job_field "fr-esc" '.state' "ready"
    assert_job_field "fr-esc" '.current_tier' "tier_1"
    assert_job_field "fr-esc" '.escalation_count' "1"
    assert_event_kind "fr-esc" "escalated"
    [ "$(_fr_ev "fr-esc" failure_routed | jq -r '.action')" = "escalated" ]
}

@test "a genuine failure whose work is nonetheless adoptable is reconciled instead of escalated" {
    _fr_make_adoptable_job "fr-esc-rec" "max_turns"

    run mother route-failure "fr-esc-rec"
    [ "$status" -eq 0 ]

    assert_job_field "fr-esc-rec" '.state' "succeeded"
    assert_job_field "fr-esc-rec" '.escalation_count' "0"
    [ "$(_fr_ev_count fr-esc-rec escalated)" = "0" ]
    [ "$(_fr_ev "fr-esc-rec" failure_routed | jq -r '.action')" = "reconciled" ]
}

@test "a genuine failure at the escalation cap stays failed, is marked routed, and records left_failed/escalation_cap" {
    _fr_make_job "fr-cap" "max_turns" '.escalation_count = 2 | .current_tier = "tier_2"'

    run mother route-failure "fr-cap"
    [ "$status" -eq 0 ]

    assert_job_field "fr-cap" '.state' "failed"
    assert_job_field "fr-cap" '.failure_routed' "true"
    assert_job_field "fr-cap" '.escalation_count' "2"
    assert_job_field "fr-cap" '.current_tier' "tier_2"
    local r; r=$(_fr_ev "fr-cap" failure_routed)
    [ "$(printf '%s' "$r" | jq -r '.action')" = "left_failed" ]
    [ "$(printf '%s' "$r" | jq -r '.why')" = "escalation_cap" ]
}

@test "with MOTHER_ESCALATION_ENABLED=0 a genuine failure stays failed and records left_failed/escalation_disabled" {
    _fr_make_job "fr-esc-off" "max_turns"
    export MOTHER_ESCALATION_ENABLED=0

    run mother route-failure "fr-esc-off"
    [ "$status" -eq 0 ]

    assert_job_field "fr-esc-off" '.state' "failed"
    assert_job_field "fr-esc-off" '.failure_routed' "true"
    assert_job_field "fr-esc-off" '.escalation_count' "0"
    [ "$(_fr_ev "fr-esc-off" failure_routed | jq -r '.why')" = "escalation_disabled" ]
}

# ===========================================================================
# Reconcile guard: a run that added no commit must not adopt a PR that was
# already there. Incident: three 429 failures at $0 and no work done, then
# `reconcile --auto` "adopted" the pre-existing PR and the job became
# `succeeded`. In route-failure's reconcile step (classes reconcile_then_hold
# and the legacy escalate class) a PR is adopted only when the job's work_dir
# repo has at least one commit past the job's base (.base_sha, else .base_ref).
# ===========================================================================

# A repo shaped like the incident: an open PR whose head is HEAD, and a job that
# added nothing on top of it. main -> pr-head (the PR's commit) <- feature/<id>.
# Usage: _fr_make_noop_job <id> <failure_reason> <mode> [extra-jq-filter]
#   mode base_is_head   .base_ref = pr-head (HEAD == base; no .base_sha)
#   mode sha_is_head    .base_ref = main (HEAD is ahead of it) but .base_sha = HEAD
#   mode sha_is_main    .base_ref = main and .base_sha = main's sha (HEAD is a commit past base; no
#                       current_run, so the base-based fallback applies)
#   mode start_is_head  base as sha_is_main, but current_run.head_sha_at_start = HEAD: the branch already
#                       carries the PR and this run added nothing
#   mode start_is_main  base as sha_is_main, current_run.head_sha_at_start = main's sha: this run
#                       committed the PR's commit
# Sets FR_PR_URL.
_fr_make_noop_job() {
    local id="$1" reason="$2" mode="$3" extra="${4:-.}"
    local repo="$MOTHER_ROOT/fr-noop-$id"
    FR_PR_URL="https://github.com/thehammer/mother/pull/9$(printf '%02d' $((RANDOM % 100)))"
    git init -q "$repo"
    git -C "$repo" config user.email "test@test.com"
    git -C "$repo" config user.name "Test"
    git -C "$repo" commit -q --allow-empty -m init
    git -C "$repo" branch -M main
    git -C "$repo" remote add origin "https://github.com/thehammer/mother.git"
    local main_sha; main_sha=$(git -C "$repo" rev-parse HEAD)
    git -C "$repo" checkout -q -b pr-head
    git -C "$repo" commit -q --allow-empty -m "the PR's own commit"
    git -C "$repo" checkout -q -b "feature/$id" pr-head
    local head; head=$(git -C "$repo" rev-parse HEAD)
    gh_mock_set_commit_pulls "$head" "$FR_PR_URL" open
    gh_mock_set_pr "$FR_PR_URL" OPEN "pr-head" "$head"
    local base_filter
    case "$mode" in
        base_is_head) base_filter='.base_ref = "pr-head"' ;;
        sha_is_head)  base_filter='.base_ref = "main" | .base_sha = "'"$head"'"' ;;
        sha_is_main)  base_filter='.base_ref = "main" | .base_sha = "'"$main_sha"'"' ;;
        start_is_head) base_filter='.base_ref = "main" | .base_sha = "'"$main_sha"'" | .current_run = {head_sha_at_start: "'"$head"'"}' ;;
        start_is_main) base_filter='.base_ref = "main" | .base_sha = "'"$main_sha"'" | .current_run = {head_sha_at_start: "'"$main_sha"'"}' ;;
        *) echo "bad mode $mode" >&2; return 1 ;;
    esac
    _fr_make_job "$id" "$reason" \
        '.work_dir = "'"$repo"'" | .repo_path = "'"$repo"'" | '"$base_filter"' | ('"$extra"')'
}

@test "reconcile guard: a max_turns failure whose HEAD == base does NOT adopt the PR already on that head; escalation is refused by the open-PR guard, so it is held" {
    _fr_make_noop_job "fr-noop-esc" "max_turns" base_is_head

    run mother route-failure "fr-noop-esc"
    [ "$status" -eq 0 ]

    [ "$(_fr_ev_count fr-noop-esc succeeded)" = "0" ]
    [ "$(_fr_ev_count fr-noop-esc reconciled)" = "0" ]
    [ "$(_fr_ev "fr-noop-esc" reconcile_skipped | jq -r '.reason')" = "no_new_commit" ]
    assert_job_field "fr-noop-esc" '.pr_url' "null"
    # Not adopted. `mother escalate` refuses while the branch has an open PR, so
    # the job is held for the operator instead of silently left failed.
    assert_job_field "fr-noop-esc" '.current_tier' "tier_0"
    assert_job_field "fr-noop-esc" '.escalation_count' "0"
    _fr_assert_held "fr-noop-esc" "max_turns" "no_new_commit"
}

@test "reconcile guard: a no_pr_no_push failure whose HEAD == base does NOT adopt the PR; it is held as nothing_to_reconcile" {
    _fr_make_noop_job "fr-noop-hold" "no_pr_no_push" base_is_head

    run mother route-failure "fr-noop-hold"
    [ "$status" -eq 0 ]

    [ "$(_fr_ev_count fr-noop-hold succeeded)" = "0" ]
    [ "$(_fr_ev_count fr-noop-hold reconciled)" = "0" ]
    [ "$(_fr_ev "fr-noop-hold" reconcile_skipped | jq -r '.reason')" = "no_new_commit" ]
    assert_job_field "fr-noop-hold" '.pr_url' "null"
    _fr_assert_held "fr-noop-hold" "no_pr_no_push" "nothing_to_reconcile"
}

@test "reconcile guard: the base is .base_sha when present — HEAD == base_sha is 'no new commit' even though base_ref is behind HEAD" {
    _fr_make_noop_job "fr-noop-sha" "max_turns" sha_is_head

    run mother route-failure "fr-noop-sha"
    [ "$status" -eq 0 ]

    [ "$(_fr_ev_count fr-noop-sha succeeded)" = "0" ]
    [ "$(_fr_ev "fr-noop-sha" reconcile_skipped | jq -r '.reason')" = "no_new_commit" ]
    assert_job_field "fr-noop-sha" '.pr_url' "null"
}

@test "reconcile guard: a rework run on a branch that already carries the PR, with no new commit since the run started, is NOT adopted (max_turns)" {
    _fr_make_noop_job "fr-noop-start" "max_turns" start_is_head

    run mother route-failure "fr-noop-start"
    [ "$status" -eq 0 ]

    [ "$(_fr_ev_count fr-noop-start succeeded)" = "0" ]
    [ "$(_fr_ev_count fr-noop-start reconciled)" = "0" ]
    [ "$(_fr_ev "fr-noop-start" reconcile_skipped | jq -r '.reason')" = "no_new_commit" ]
    [ "$(jq -r .state "$JOBS_DIR/fr-noop-start.json")" != "succeeded" ]
    assert_job_field "fr-noop-start" '.pr_url' "null"
}

@test "reconcile guard fallback: without head_sha_at_start, a commit past .base_sha counts as work" {
    _fr_make_noop_job "fr-noop-fb" "max_turns" sha_is_main

    run mother route-failure "fr-noop-fb"
    [ "$status" -eq 0 ]

    assert_job_field "fr-noop-fb" '.state' "succeeded"
    [ "$(_fr_ev_count fr-noop-fb reconcile_skipped)" = "0" ]
}

@test "reconcile guard control: HEAD moved past the run's starting head is real work, so the PR is adopted" {
    _fr_make_noop_job "fr-noop-ctl" "max_turns" start_is_main

    run mother route-failure "fr-noop-ctl"
    [ "$status" -eq 0 ]

    assert_job_field "fr-noop-ctl" '.state' "succeeded"
    assert_job_field "fr-noop-ctl" '.pr_url' "$FR_PR_URL"
    [ "$(_fr_ev_count fr-noop-ctl reconcile_skipped)" = "0" ]
    [ "$(_fr_ev "fr-noop-ctl" failure_routed | jq -r '.action')" = "reconciled" ]
}

@test "reconcile guard: a work_dir that is not a git repo keeps the old behaviour (no reconcile_skipped, escalates)" {
    mkdir -p "$MOTHER_ROOT/not-a-repo"
    _fr_make_job "fr-norepo" "max_turns" '.work_dir = "'"$MOTHER_ROOT"'/not-a-repo"'

    run mother route-failure "fr-norepo"
    [ "$status" -eq 0 ]

    [ "$(_fr_ev_count fr-norepo reconcile_skipped)" = "0" ]
    assert_job_field "fr-norepo" '.state' "ready"
    assert_job_field "fr-norepo" '.escalation_count' "1"
}

@test "route-failure refuses a job that is not failed and changes nothing" {
    make_job "fr-running" "running"
    local before; before=$(cat "$JOBS_DIR/fr-running.json")

    run mother route-failure "fr-running"

    [ "$(cat "$JOBS_DIR/fr-running.json")" = "$before" ]
    [ "$(_fr_ev_count fr-running failure_routed)" = "0" ]
}

# ===========================================================================
# The hold is a real operator handoff
# ===========================================================================

@test "mother status renders an [OPERATOR-HOLD] marker for a held job" {
    _fr_make_job "fr-status" "branch_create_failed"
    run mother route-failure "fr-status"
    [ "$status" -eq 0 ]

    run mother status "fr-status"
    [ "$status" -eq 0 ]
    [[ "$output" == *"[OPERATOR-HOLD]"* ]]
}

@test "a held job can be adopted with mother reconcile --pr-url --yes, which clears the hold markers" {
    _fr_make_job "fr-hold-rec" "rework_no_new_commit"
    run mother route-failure "fr-hold-rec"
    _fr_assert_held "fr-hold-rec" "rework_no_new_commit" "rework_no_new_commit"

    local url="https://github.com/thehammer/mother/pull/840"
    gh_mock_set_pr "$url" OPEN "feature/fr-hold-rec"

    run mother reconcile "fr-hold-rec" --pr-url "$url" --yes
    [ "$status" -eq 0 ]

    assert_job_field "fr-hold-rec" '.state' "succeeded"
    assert_job_field "fr-hold-rec" '.pr_url' "$url"
    assert_job_field "fr-hold-rec" '.activity' "null"
    assert_job_field "fr-hold-rec" '.paused_reason' "null"
}

@test "a held job can be re-dispatched with mother retry, which clears the hold markers" {
    _fr_make_job "fr-hold-retry" "branch_create_failed"
    run mother route-failure "fr-hold-retry"
    _fr_assert_held "fr-hold-retry" "branch_create_failed" "branch_create_failed"

    run mother retry "fr-hold-retry"
    [ "$status" -eq 0 ]

    assert_job_field "fr-hold-retry" '.state' "ready"
    assert_job_field "fr-hold-retry" '.activity' "null"
    assert_job_field "fr-hold-retry" '.paused_reason' "null"
}

@test "an ordinary awaiting job (not an operator hold) is still refused by both retry and reconcile" {
    make_job "fr-plain-await" "awaiting" \
        '.paused_reason = "user" | .question = "Which schema should I use?"'

    run mother retry "fr-plain-await"
    [ "$status" -ne 0 ]
    assert_job_field "fr-plain-await" '.state' "awaiting"

    run mother reconcile "fr-plain-await" --pr-url "https://github.com/thehammer/mother/pull/850" --yes
    [ "$status" -ne 0 ]
    assert_job_field "fr-plain-await" '.state' "awaiting"
}
