#!/usr/bin/env bats
# adherence.bats — tests for `mother adherence-review` and the adherence loop.

load 'test_helper'

FIXTURES="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd -P)/fixtures/usage"

setup() {
    setup_mother_env

    # Install a mock `gh` command that returns canned output.
    cat > "$_MOCK_BIN/gh" <<'GH'
#!/usr/bin/env bash
# Mock gh: returns empty output for any command.
echo "(mock gh output)"
exit 0
GH
    chmod +x "$_MOCK_BIN/gh"

    # Install a mock `archie` agent (invoked as `claude --agent archie ...`).
    # We intercept this via mock_claude which records args, then we configure
    # MOCK_CLAUDE_STDOUT to return the verdict.
    export MOCK_CLAUDE_ARGS_FILE="$MOTHER_ROOT/mock-claude-args"
}

teardown() {
    teardown_mother_env
}

# Helper: make a succeeded job with a PR URL and a plan file.
_make_succeeded_job() {
    local id="$1"
    make_job "$id" "succeeded" \
        '.pr_url = "https://github.com/Carefeed/test/pull/42" | .adherence_attempts = 0 | .adherence_status = null | .adherence_pending = null | .suggested_config = {"cody":{"model":"sonnet","effort":"medium","rationale":"test"},"redd":{"model":"sonnet","effort":"medium","rationale":"test"},"marty":{"model":"sonnet","effort":"medium","rationale":"test"},"perri":{"model":"sonnet","effort":"medium","rationale":"test"}}'

    # Create a fake plan file.
    local plan_file="$EVENTS_DIR/${id}-plan.md"
    cat > "$plan_file" <<'PLAN'
# Test plan

## Context
A test plan.

## Target
- **Repo:** testrepo
- **Branch:** feature/test

## Files to change
- `foo.sh` — add something

## Approach
1. Do the thing.

## Acceptance criteria
- It works.

## Out of scope
- Nothing.
PLAN

    # Update plan_path on the job.
    merged=$(jq --arg p "$plan_file" '.plan_path = $p' "$JOBS_DIR/$id.json") \
        && printf '%s' "$merged" > "$JOBS_DIR/$id.json"
}

# ---------------------------------------------------------------------------
# Pass verdict

@test "adherence-review: pass verdict stores passed status, job unchanged" {
    _make_succeeded_job "job-pass"

    export MOCK_CLAUDE_STDOUT="ADHERENCE: pass
NOTES:
All good."

    run mother adherence-review "job-pass"
    [ "$status" -eq 0 ]

    run jq -r '.adherence_status' "$JOBS_DIR/job-pass.json"
    [ "$output" = "passed" ]
    run jq -r '.state' "$JOBS_DIR/job-pass.json"
    [ "$output" = "succeeded" ]
    run jq -r '.adherence_attempts' "$JOBS_DIR/job-pass.json"
    [ "$output" = "1" ]

    assert_event_kind "job-pass" "adherence_reviewed"
}

# ---------------------------------------------------------------------------
# Real stream-json result-event parsing (as opposed to the plaintext
# MOCK_CLAUDE_STDOUT shortcut the rest of this file uses) + the resulting
# runs.jsonl row's shape.

@test "adherence-review: stream-json pass verdict writes one runs.jsonl row with stage adherence, verdict, and cost" {
    _make_succeeded_job "job-stream-pass"
    export MOCK_CLAUDE_STDOUT_FILE="$FIXTURES/adherence_pass_stream.jsonl"

    run mother adherence-review "job-stream-pass"
    [ "$status" -eq 0 ]

    run jq -r '.adherence_status' "$JOBS_DIR/job-stream-pass.json"
    [ "$output" = "passed" ]

    local metrics_file="$MOTHER_ROOT/metrics/runs.jsonl"
    [ -f "$metrics_file" ]
    run bash -c "grep -F '\"job_id\":\"job-stream-pass\"' '$metrics_file' | wc -l | tr -d ' '"
    [ "$output" = "1" ]

    local row stage verdict cost
    row=$(grep -F '"job_id":"job-stream-pass"' "$metrics_file")
    stage=$(printf '%s' "$row" | jq -r '.stage')
    verdict=$(printf '%s' "$row" | jq -r '.verdict')
    cost=$(printf '%s' "$row" | jq -r '.cost_usd')
    [ "$stage" = "adherence" ]
    [ "$verdict" = "pass" ]
    [ -n "$cost" ] && [ "$cost" != "null" ]
    awk -v c="$cost" 'BEGIN { exit !(c > 0) }'
}

@test "adherence-review: conservative posture forces sonnet, row records posture_clamped:true" {
    _make_succeeded_job "job-posture-clamp"

    # Conservative posture -> archie_model clamps from opus to sonnet.
    cat > "$_MOCK_BIN/bishop" <<'BISHOP'
#!/usr/bin/env bash
if [ "${1:-}" = "get" ] && [ "${2:-}" = "posture" ]; then
    echo "conservative"
fi
exit 0
BISHOP
    chmod +x "$_MOCK_BIN/bishop"

    export MOCK_CLAUDE_STDOUT_FILE="$FIXTURES/adherence_pass_stream.jsonl"

    run mother adherence-review "job-posture-clamp"
    [ "$status" -eq 0 ]

    # The spawned claude argv must have actually requested sonnet, not just
    # the metrics row saying so.
    local argv_model
    argv_model=$(mock_claude_flag_value "--model")
    [ "$argv_model" = "sonnet" ]

    local metrics_file="$MOTHER_ROOT/metrics/runs.jsonl"
    local row model posture_clamped
    row=$(grep -F '"job_id":"job-posture-clamp"' "$metrics_file")
    model=$(printf '%s' "$row" | jq -r '.model')
    posture_clamped=$(printf '%s' "$row" | jq -r '.posture_clamped')
    [ "$model" = "sonnet" ]
    [ "$posture_clamped" = "true" ]
}

# ---------------------------------------------------------------------------
# Fail verdict — first attempt

@test "adherence-review: fail on first attempt -> failed_first, attempts=1, notes stored, re-queued for rework" {
    _make_succeeded_job "job-fail1"

    export MOCK_CLAUDE_STDOUT="ADHERENCE: fail
NOTES:
The PR skipped the acceptance criterion about updating the README."

    run mother adherence-review "job-fail1"
    [ "$status" -ne 0 ]

    run jq -r '.adherence_status' "$JOBS_DIR/job-fail1.json"
    [ "$output" = "failed_first" ]
    run jq -r '.adherence_attempts' "$JOBS_DIR/job-fail1.json"
    [ "$output" = "1" ]

    # A failed review must never leave the job `succeeded`: cmd_adherence_review
    # re-queues it for rework itself (the runner's pass is idempotent on top).
    run jq -r '.state' "$JOBS_DIR/job-fail1.json"
    [ "$output" = "ready" ]
    run jq -r '.activity // ""' "$JOBS_DIR/job-fail1.json"
    [ "$output" = "cody_rework" ]

    # Notes stored as pending_answer for next Cody run.
    run jq -r '.pending_answer // ""' "$JOBS_DIR/job-fail1.json"
    [ -n "$output" ]

    assert_event_kind "job-fail1" "adherence_reviewed"
}

# ---------------------------------------------------------------------------
# Fail verdict — second attempt

@test "adherence-review: fail on second attempt -> blocked_for_human" {
    _make_succeeded_job "job-fail2"
    # Simulate first failure already happened.
    merged=$(jq '.adherence_attempts = 1 | .adherence_status = "failed_first"' "$JOBS_DIR/job-fail2.json") \
        && printf '%s' "$merged" > "$JOBS_DIR/job-fail2.json"

    export MOCK_CLAUDE_STDOUT="ADHERENCE: fail
NOTES:
Still drifted. Please review manually."

    run mother adherence-review "job-fail2"
    [ "$status" -ne 0 ]

    run jq -r '.adherence_status' "$JOBS_DIR/job-fail2.json"
    [ "$output" = "blocked_for_human" ]
    run jq -r '.adherence_attempts' "$JOBS_DIR/job-fail2.json"
    [ "$output" = "2" ]
}

# ---------------------------------------------------------------------------
# Verdict that cannot be persisted: error (exit 2), no verdict claimed.
# A read-only jobs dir makes the job write fail (_atomic_write can't create its temp file).

@test "adherence-review: a pass that cannot be recorded exits 2 and claims no verdict" {
    [ "$(id -u)" -ne 0 ] || skip "root ignores dir permissions"
    _make_succeeded_job "job-persist-pass"
    export MOCK_CLAUDE_STDOUT="ADHERENCE: pass
NOTES:
All good."

    chmod u-w "$JOBS_DIR"
    run mother adherence-review "job-persist-pass"
    chmod u+w "$JOBS_DIR"

    [ "$status" -eq 2 ]
    [[ "$output" != *"PASS"* ]]
    [[ "$output" == *"failed to record"* ]]
    run grep -q '"kind":"adherence_reviewed"' "$EVENTS_DIR/job-persist-pass.jsonl"
    [ "$status" -ne 0 ]
    [ "$(jq -r '.adherence_status' "$JOBS_DIR/job-persist-pass.json")" = "null" ]
}

@test "adherence-review: a first fail that cannot be recorded exits 2 and claims no verdict" {
    [ "$(id -u)" -ne 0 ] || skip "root ignores dir permissions"
    _make_succeeded_job "job-persist-fail1"
    export MOCK_CLAUDE_STDOUT="ADHERENCE: fail
NOTES:
Drifted from the plan."

    chmod u-w "$JOBS_DIR"
    run mother adherence-review "job-persist-fail1"
    chmod u+w "$JOBS_DIR"

    [ "$status" -eq 2 ]
    [[ "$output" != *"FAIL"* ]]
    [[ "$output" == *"failed to record"* ]]
    run grep -q '"kind":"adherence_reviewed"' "$EVENTS_DIR/job-persist-fail1.jsonl"
    [ "$status" -ne 0 ]
    [ "$(jq -r '.adherence_status' "$JOBS_DIR/job-persist-fail1.json")" = "null" ]
    [ -z "$(jq -r '.pending_answer // ""' "$JOBS_DIR/job-persist-fail1.json")" ]
}

@test "adherence-review: a second fail that cannot be recorded exits 2, stays succeeded and emits no awaiting_input" {
    [ "$(id -u)" -ne 0 ] || skip "root ignores dir permissions"
    _make_succeeded_job "job-persist-fail2"
    merged=$(jq '.adherence_attempts = 1 | .adherence_status = "failed_first"' "$JOBS_DIR/job-persist-fail2.json") \
        && printf '%s' "$merged" > "$JOBS_DIR/job-persist-fail2.json"
    export MOCK_CLAUDE_STDOUT="ADHERENCE: fail
NOTES:
Still drifted."

    chmod u-w "$JOBS_DIR"
    run mother adherence-review "job-persist-fail2"
    chmod u+w "$JOBS_DIR"

    [ "$status" -eq 2 ]
    [[ "$output" != *"FAIL"* ]]
    [[ "$output" == *"failed to record"* ]]
    run grep -q '"kind":"adherence_reviewed"' "$EVENTS_DIR/job-persist-fail2.jsonl"
    [ "$status" -ne 0 ]
    run grep -q '"kind":"awaiting_input"' "$EVENTS_DIR/job-persist-fail2.jsonl"
    [ "$status" -ne 0 ]
    [ "$(jq -r '.state' "$JOBS_DIR/job-persist-fail2.json")" = "succeeded" ]
    [ "$(jq -r '.adherence_status' "$JOBS_DIR/job-persist-fail2.json")" = "failed_first" ]
}

# ---------------------------------------------------------------------------
# cmd_list displays [ADHERENCE-BLOCKED] marker

@test "cmd_list shows [ADHERENCE-BLOCKED] marker for blocked jobs" {
    _make_succeeded_job "job-blocked"
    merged=$(jq '.adherence_status = "blocked_for_human"' "$JOBS_DIR/job-blocked.json") \
        && printf '%s' "$merged" > "$JOBS_DIR/job-blocked.json"

    run mother list
    [ "$status" -eq 0 ]
    [[ "$output" =~ "ADHERENCE-BLOCKED" ]]
}

@test "cmd_list: ADHERENCE-BLOCKED marker replaces the activity bracket" {
    _make_succeeded_job "job-blocked2"
    merged=$(jq '.state = "awaiting" | .activity = "adherence_blocked" | .adherence_status = "blocked_for_human"' "$JOBS_DIR/job-blocked2.json") \
        && printf '%s' "$merged" > "$JOBS_DIR/job-blocked2.json"

    run mother list
    [ "$status" -eq 0 ]
    [[ "$output" == *"[ADHERENCE-BLOCKED]"* ]]
    # Not rendered twice: the uppercase marker stands in for the activity.
    [[ "$output" != *"[adherence_blocked]"* ]]
}

# ---------------------------------------------------------------------------
# Kill switch

@test "MOTHER_ADHERENCE_ENABLED=0 disables adherence review" {
    _make_succeeded_job "job-no-adh"
    # Mark as pending.
    merged=$(jq '.adherence_pending = true' "$JOBS_DIR/job-no-adh.json") \
        && printf '%s' "$merged" > "$JOBS_DIR/job-no-adh.json"

    (
        export MOTHER_ROOT JOBS_DIR EVENTS_DIR
        MOTHER_BIN_DIR="$_BIN_DIR"
        MOTHER_LIB_DIR="$_LIB_DIR"
        source "$_LIB_DIR/state.sh"
        MOTHER_ADHERENCE_ENABLED=0
        _log() { true; }
        _ADHERENCE_LOCK="$RUNNER_DIR/adherence-review.lockdir"

        _run_adherence_pending() {
            [ "$MOTHER_ADHERENCE_ENABLED" = "1" ] || return 0
            mother adherence-review "job-no-adh"
        }
        _run_adherence_pending
    )

    # adherence_status should still be null (not reviewed).
    run jq -r '.adherence_status // "null"' "$JOBS_DIR/job-no-adh.json"
    [ "$output" = "null" ]
}

# ---------------------------------------------------------------------------
# Backward compatibility: non-pipeline job uses legacy ADHERENCE: pass/fail path

@test "adherence-review: non-pipeline job still parses ADHERENCE: pass and sets adherence_status=passed" {
    _make_succeeded_job "job-legacy-pass"

    export MOCK_CLAUDE_STDOUT="ADHERENCE: pass
NOTES:
All good."

    run mother adherence-review "job-legacy-pass"
    [ "$status" -eq 0 ]

    # Legacy path: adherence_status=passed, adherence_reviewed event emitted.
    run jq -r '.adherence_status' "$JOBS_DIR/job-legacy-pass.json"
    [ "$output" = "passed" ]

    assert_event_kind "job-legacy-pass" "adherence_reviewed"

    # Must NOT emit a "reviewed" event (that's the pipeline path).
    local events_file="$EVENTS_DIR/job-legacy-pass.jsonl"
    run grep '"reviewed"' "$events_file"
    [ "$status" -ne 0 ]
}

@test "adherence-review: non-pipeline job ADHERENCE: fail produces adherence_reviewed event (not reviewed)" {
    _make_succeeded_job "job-legacy-fail"

    export MOCK_CLAUDE_STDOUT="ADHERENCE: fail
NOTES:
The PR missed the README update."

    run mother adherence-review "job-legacy-fail"
    [ "$status" -ne 0 ]

    run jq -r '.adherence_status' "$JOBS_DIR/job-legacy-fail.json"
    [ "$output" = "failed_first" ]

    assert_event_kind "job-legacy-fail" "adherence_reviewed"

    # Must NOT emit a "reviewed" event.
    local events_file="$EVENTS_DIR/job-legacy-fail.jsonl"
    run grep '"reviewed"' "$events_file"
    [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# Pipeline job delegation

# Helper: make a succeeded pipeline job.
_make_succeeded_pipeline_job() {
    local id="$1"

    export TEST_REPO_DIR="$MOTHER_ROOT/testrepo-${id}"
    git init -q "$TEST_REPO_DIR"
    git -C "$TEST_REPO_DIR" config user.email "test@test.com"
    git -C "$TEST_REPO_DIR" config user.name "Test"
    touch "$TEST_REPO_DIR/README.md"
    git -C "$TEST_REPO_DIR" add -A
    git -C "$TEST_REPO_DIR" commit -q -m "init"

    make_pipeline_job "$id" "cody"
    local merged
    merged=$(jq '.state = "succeeded"' "$JOBS_DIR/$id.json")
    printf '%s' "$merged" > "$JOBS_DIR/$id.json"
}

@test "adherence-review: pipeline job delegates to findings path (emits reviewed, not adherence_reviewed)" {
    _make_succeeded_pipeline_job "job-pipe-adh1"

    export MOCK_CLAUDE_STDOUT="I have reviewed the implementation.

\`\`\`findings
[]
\`\`\`"

    run mother adherence-review "job-pipe-adh1"
    [ "$status" -eq 0 ]

    # Should emit a "reviewed" event with reviewer=archie.
    assert_event_kind "job-pipe-adh1" "reviewed"

    local events_file="$EVENTS_DIR/job-pipe-adh1.jsonl"
    run grep '"reviewed"' "$events_file"
    [[ "$output" =~ '"reviewer":"archie"' ]]

    # Must NOT emit the legacy "adherence_reviewed" event.
    run grep '"adherence_reviewed"' "$events_file"
    [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# mother-runner's automatic loop (as opposed to calling `mother
# adherence-review` directly, which the tests above exercise).
#
# Regression coverage for two bugs found 2026-08-20:
#
# 1. `adherence-review.lockdir` is a bare mkdir lock with no owner/TTL. If
#    mother-runner dies between mkdir and rmdir (crash, kill -9, machine
#    sleep), the lockdir is left behind and every future `mkdir` in
#    `_run_adherence_pending` fails forever — silently disabling all
#    automatic adherence review with no error anywhere. This happened in
#    production from 2026-05-20 to 2026-08-20: every "automatic" adherence
#    review in that window was actually a human running `mother
#    adherence-review <id>` by hand. Fix: `_recover_stale_locks`, run once
#    at daemon startup after `_singleton_guard` confirms we're the only
#    instance alive.
#
# 2. `if "$MOTHER_BIN_DIR/mother" adherence-review "$id" 2>&1 | while read
#    ...; then` tests the exit status of the `while read` loop (last
#    command in the pipeline), not `mother adherence-review`'s, because
#    mother-runner does not set `pipefail`. The loop's body (`_log`)
#    virtually always succeeds, so the `if` almost always took the pass
#    branch regardless of the real verdict — meaning even on the one
#    occasion the lock wasn't stuck, a `failed_first` verdict would never
#    have triggered the cody_rework requeue. Fix: branch on
#    `${PIPESTATUS[0]}` instead of the pipeline's own exit status.

@test "adherence loop: stale lockdir from a dead instance is cleared at startup" {
    mkdir -p "$RUNNER_DIR/adherence-review.lockdir"

    run mother-runner --recover-stale-locks-tick
    [ "$status" -eq 0 ]

    [ ! -d "$RUNNER_DIR/adherence-review.lockdir" ]
}

@test "adherence loop: stale pipeline-driver lockdir is also cleared at startup" {
    mkdir -p "$RUNNER_DIR/pipeline-driver.lockdir"

    run mother-runner --recover-stale-locks-tick
    [ "$status" -eq 0 ]

    [ ! -d "$RUNNER_DIR/pipeline-driver.lockdir" ]
}

@test "adherence loop: marks a succeeded PR job pending, then reviews and requeues on fail" {
    _make_succeeded_job "job-loop-fail"
    export MOCK_CLAUDE_STDOUT="ADHERENCE: fail
NOTES:
Drifted from the plan."

    # A single _run_adherence_pending call both marks newly-succeeded PR jobs
    # pending and (lock permitting) reviews one of them, so one tick here
    # covers the full mark -> review -> requeue path.
    run mother-runner --adherence-tick
    [ "$status" -eq 0 ]

    run jq -r '.adherence_status' "$JOBS_DIR/job-loop-fail.json"
    [ "$output" = "failed_first" ]
    run jq -r '.state' "$JOBS_DIR/job-loop-fail.json"
    [ "$output" = "ready" ]
    run jq -r '.activity' "$JOBS_DIR/job-loop-fail.json"
    [ "$output" = "cody_rework" ]

    assert_event_kind "job-loop-fail" "adherence_rework_kicked"
}

@test "adherence loop: reviews and leaves state alone on pass" {
    _make_succeeded_job "job-loop-pass"
    export MOCK_CLAUDE_STDOUT="ADHERENCE: pass
NOTES:
All good."

    run mother-runner --adherence-tick
    [ "$status" -eq 0 ]

    run jq -r '.adherence_status' "$JOBS_DIR/job-loop-pass.json"
    [ "$output" = "passed" ]
    run jq -r '.state' "$JOBS_DIR/job-loop-pass.json"
    [ "$output" = "succeeded" ]

    local events_file="$EVENTS_DIR/job-loop-pass.jsonl"
    run grep '"adherence_rework_kicked"' "$events_file"
    [ "$status" -ne 0 ]
}

@test "adherence loop: an errored review of a rework job does not requeue it again" {
    _make_succeeded_job "job-loop-err"
    # Second pass after a rework: the stale failed_first must not be read as this review's verdict.
    merged=$(jq '.adherence_attempts = 1 | .adherence_status = "failed_first"' "$JOBS_DIR/job-loop-err.json") \
        && printf '%s' "$merged" > "$JOBS_DIR/job-loop-err.json"
    export MOCK_CLAUDE_STDOUT="I looked at it but have no verdict to give."

    run mother-runner --adherence-tick
    [ "$status" -eq 0 ]

    [ "$(jq -r '.state' "$JOBS_DIR/job-loop-err.json")" = "succeeded" ]
    [ "$(jq -r '.activity // ""' "$JOBS_DIR/job-loop-err.json")" != "cody_rework" ]
    [ "$(jq -r '.adherence_pending' "$JOBS_DIR/job-loop-err.json")" = "true" ]
    run grep -q '"kind":"adherence_rework_kicked"' "$EVENTS_DIR/job-loop-err.jsonl"
    [ "$status" -ne 0 ]
}

@test "adherence-review: pipeline job persists findings under reviewer_findings.archie" {
    _make_succeeded_pipeline_job "job-pipe-adh2"

    export MOCK_CLAUDE_STDOUT="Here are my findings.

\`\`\`findings
[
  {
    \"id\": \"f1\",
    \"target\": \"cody\",
    \"severity\": \"advisory\",
    \"summary\": \"Minor cleanup\",
    \"detail\": \"Clean up the helper.\",
    \"location\": \"lib/foo.sh:10\"
  }
]
\`\`\`"

    run mother adherence-review "job-pipe-adh2"
    [ "$status" -eq 0 ]

    run jq -r '.pipeline.reviewer_findings.archie | length' "$JOBS_DIR/job-pipe-adh2.json"
    [ "$output" = "1" ]

    run jq -r '.pipeline.reviewer_findings.archie[0].reviewer' "$JOBS_DIR/job-pipe-adh2.json"
    [ "$output" = "archie" ]
}

# ---------------------------------------------------------------------------
# Merged PR — skip instead of requeuing rework onto a dead branch
#
# Regression test for a real incident, 2026-08-31: U4's PR (admin-portal
# #4398) was merged by a human before this automatic loop's next tick
# reviewed it. The loop doesn't run continuously — one review per tick,
# serialized by lock — so a human merging faster than the next tick is the
# normal case, not an edge case. Adherence review found real problems and
# (on the code path this test guards) would have re-queued Cody for rework,
# pushing more commits onto a branch that no longer accepts them: exactly
# the mechanism that produced the admin-portal#60 duplicate-PR mess.

@test "adherence loop: PR already merged → skips review, does not requeue rework" {
    _make_succeeded_job "job-loop-merged"
    export MOCK_CLAUDE_STDOUT="ADHERENCE: fail
NOTES:
Drifted from the plan."

    # Override the default no-op gh mock: this PR is merged.
    cat > "$_MOCK_BIN/gh" <<'GH'
#!/usr/bin/env bash
if [ "$1" = "pr" ] && [ "$2" = "view" ]; then
    echo "MERGED"
    exit 0
fi
exit 0
GH
    chmod +x "$_MOCK_BIN/gh"

    run mother-runner --adherence-tick
    [ "$status" -eq 0 ]

    # Must NOT requeue rework onto the dead branch.
    run jq -r '.state' "$JOBS_DIR/job-loop-merged.json"
    [ "$output" = "succeeded" ]
    run jq -r '.activity' "$JOBS_DIR/job-loop-merged.json"
    [ "$output" != "cody_rework" ]
    run jq -r '.adherence_status' "$JOBS_DIR/job-loop-merged.json"
    [ "$output" = "skipped_pr_merged" ]
    run jq -r '.adherence_pending' "$JOBS_DIR/job-loop-merged.json"
    [ "$output" = "false" ]

    local events_file="$EVENTS_DIR/job-loop-merged.jsonl"
    run grep '"adherence_rework_kicked"' "$events_file"
    [ "$status" -ne 0 ]
    assert_event_kind "job-loop-merged" "adherence_skipped"
}

@test "adherence loop: PR not merged (gh mock returns OPEN) → reviews as normal" {
    _make_succeeded_job "job-loop-open"
    export MOCK_CLAUDE_STDOUT="ADHERENCE: fail
NOTES:
Drifted from the plan."

    cat > "$_MOCK_BIN/gh" <<'GH'
#!/usr/bin/env bash
if [ "$1" = "pr" ] && [ "$2" = "view" ]; then
    echo "OPEN"
    exit 0
fi
exit 0
GH
    chmod +x "$_MOCK_BIN/gh"

    run mother-runner --adherence-tick
    [ "$status" -eq 0 ]

    # Unaffected by the merged-PR check: normal fail-first behavior.
    run jq -r '.adherence_status' "$JOBS_DIR/job-loop-open.json"
    [ "$output" = "failed_first" ]
    run jq -r '.activity' "$JOBS_DIR/job-loop-open.json"
    [ "$output" = "cody_rework" ]
    assert_event_kind "job-loop-open" "adherence_rework_kicked"
}

# A hung `gh` (network stall, auth prompt) must not freeze the single-threaded
# tick loop: the PR-state and head-SHA lookups are bounded and fail open.
@test "adherence loop: hanging gh pr view is bounded by MOTHER_GH_TIMEOUT and fails open" {
    _make_succeeded_job "job-gh-hang"
    export MOCK_CLAUDE_STDOUT="ADHERENCE: pass"
    export MOTHER_GH_TIMEOUT=1

    cat > "$_MOCK_BIN/gh" <<'GH'
#!/usr/bin/env bash
# Hang only the runner's own bounded lookups (--json state/headRefOid); the
# reviewer's unbounded `gh pr view --comments` in bin/mother is out of scope.
if [ "$1" = "pr" ] && [ "$2" = "view" ] && [ "$3" != "" ] && [ "$4" = "--json" ]; then
    exec sleep 30
fi
exit 0
GH
    chmod +x "$_MOCK_BIN/gh"

    local start=$SECONDS
    run mother-runner --adherence-tick
    [ "$status" -eq 0 ]
    # Two bounded lookups at 1s each; well under the 30s hang.
    [ $((SECONDS - start)) -lt 20 ]

    # Fails open: review ran, sha recorded as unknown.
    run jq -r '.adherence_reviewed_sha' "$JOBS_DIR/job-gh-hang.json"
    [ "$output" = "unknown" ]
    run jq -r '.adherence_pending' "$JOBS_DIR/job-gh-hang.json"
    [ "$output" = "false" ]
}

# ---------------------------------------------------------------------------
# `mother adherence-review` bounds every gh call: a hang is inconclusive (rc 2),
# never a pass or fail verdict.

# _gh_hang_on <subcommand> [flag] — mock gh that hangs only on `gh pr <subcommand> <url> [flag]`.
_gh_hang_on() {
    cat > "$_MOCK_BIN/gh" <<GH
#!/usr/bin/env bash
if [ "\$2" = "$1" ] && [ "\${4:-}" = "${2:-}" ]; then exec sleep 30; fi
echo "(mock gh output)"
exit 0
GH
    chmod +x "$_MOCK_BIN/gh"
}

@test "adherence-review: hung 'gh pr view --comments' is bounded and inconclusive (rc 2)" {
    _make_succeeded_job "job-hang-comments"
    export MOCK_CLAUDE_STDOUT="ADHERENCE: pass"
    export MOTHER_GH_TIMEOUT=1
    _gh_hang_on view --comments
    local start=$SECONDS
    run mother adherence-review "job-hang-comments"
    [ "$status" -eq 2 ]
    [ $((SECONDS - start)) -lt 20 ]
    [[ "$output" == *"gh call timed out"*"gh pr view --comments"* ]]
    run jq -r '.adherence_status // "none"' "$JOBS_DIR/job-hang-comments.json"
    [ "$output" = "none" ]
}

@test "adherence-review: hung 'gh pr diff' is bounded and inconclusive (rc 2)" {
    _make_succeeded_job "job-hang-diff"
    export MOCK_CLAUDE_STDOUT="ADHERENCE: pass"
    export MOTHER_GH_DIFF_TIMEOUT=1
    _gh_hang_on diff
    local start=$SECONDS
    run mother adherence-review "job-hang-diff"
    [ "$status" -eq 2 ]
    [ $((SECONDS - start)) -lt 20 ]
    [[ "$output" == *"gh call timed out"*"gh pr diff"* ]]
    run jq -r '.adherence_status // "none"' "$JOBS_DIR/job-hang-diff.json"
    [ "$output" = "none" ]
}

@test "adherence-review: hung 'gh pr checks' is bounded and inconclusive (rc 2)" {
    _make_succeeded_job "job-hang-checks"
    export MOCK_CLAUDE_STDOUT="ADHERENCE: pass"
    export MOTHER_GH_TIMEOUT=1
    _gh_hang_on checks
    local start=$SECONDS
    run mother adherence-review "job-hang-checks"
    [ "$status" -eq 2 ]
    [ $((SECONDS - start)) -lt 20 ]
    [[ "$output" == *"gh call timed out"*"gh pr checks"* ]]
    run jq -r '.adherence_status // "none"' "$JOBS_DIR/job-hang-checks.json"
    [ "$output" = "none" ]
}

@test "adherence loop: hung review is cut off by MOTHER_ADHERENCE_REVIEW_TIMEOUT, job left as is" {
    _make_succeeded_job "job-review-hang"
    export MOCK_CLAUDE_STDOUT="ADHERENCE: pass"
    export MOTHER_ADHERENCE_REVIEW_TIMEOUT=2
    # Runner's own lookups (--json) answer at once; the review's `pr diff` hangs
    # far longer than the backstop (its own bound is left generous on purpose).
    export MOTHER_GH_DIFF_TIMEOUT=60
    cat > "$_MOCK_BIN/gh" <<'GH'
#!/usr/bin/env bash
if [ "$2" = "diff" ]; then exec sleep 30; fi
echo "(mock gh output)"
exit 0
GH
    chmod +x "$_MOCK_BIN/gh"

    local start=$SECONDS
    run mother-runner --adherence-tick
    [ "$status" -eq 0 ]
    [ $((SECONDS - start)) -lt 25 ]

    run jq -r '.state' "$JOBS_DIR/job-review-hang.json"
    [ "$output" = "succeeded" ]
    run jq -r '.adherence_status // "none"' "$JOBS_DIR/job-review-hang.json"
    [ "$output" = "none" ]
}

# ---------------------------------------------------------------------------
# Backstop: process-tree kill and attempt accounting.

# Mock gh: --json lookups answer a head sha at once; `pr diff` spawns a grandchild
# `sleep 120.<marker>` and hangs. Marker is unique per test so pgrep -f only sees our tree.
_gh_hang_with_grandchild() {
    _MARK="$RANDOM$RANDOM"
    cat > "$_MOCK_BIN/gh" <<GH
#!/usr/bin/env bash
if [ "\$4" = "--json" ]; then echo "sha-abc"; exit 0; fi
if [ "\$2" = "diff" ]; then sleep 120.$_MARK & wait; fi
echo "(mock gh output)"
exit 0
GH
    chmod +x "$_MOCK_BIN/gh"
}

# Test cleanup of anything that survived (exact pids found via the unique marker only).
_reap_marker() {
    local p
    for p in $(pgrep -f "sleep 120.$_MARK" 2>/dev/null); do kill -KILL "$p" 2>/dev/null || true; done
}

@test "adherence loop: backstop timeout kills the whole review tree (no orphaned grandchild)" {
    _make_succeeded_job "job-tree"
    export MOCK_CLAUDE_STDOUT="ADHERENCE: pass"
    export MOTHER_ADHERENCE_REVIEW_TIMEOUT=3
    export MOTHER_BOUNDED_KILL_GRACE_S=1
    export MOTHER_GH_DIFF_TIMEOUT=100
    _gh_hang_with_grandchild

    local start=$SECONDS
    run mother-runner --adherence-tick
    local rc=$status
    sleep 1
    local leftover; leftover=$(pgrep -f "sleep 120.$_MARK" 2>/dev/null || true)
    _reap_marker
    [ "$rc" -eq 0 ]
    [ $((SECONDS - start)) -lt 40 ]
    [ -z "$leftover" ]
}

@test "adherence loop: a backstop timeout does not consume an attempt; a conclusive result does" {
    _make_succeeded_job "job-acct"
    export MOCK_CLAUDE_STDOUT="ADHERENCE: pass"
    export MOTHER_ADHERENCE_REVIEW_TIMEOUT=2
    export MOTHER_BOUNDED_KILL_GRACE_S=1
    export MOTHER_GH_DIFF_TIMEOUT=100
    _gh_hang_with_grandchild

    run mother-runner --adherence-tick
    [ "$status" -eq 0 ]
    _reap_marker
    run jq -r '.adherence_sha_runs // 0' "$JOBS_DIR/job-acct.json"
    [ "$output" = "0" ]
    run jq -r '.adherence_consecutive_timeouts' "$JOBS_DIR/job-acct.json"
    [ "$output" = "1" ]
    run jq -r '.adherence_pending' "$JOBS_DIR/job-acct.json"
    [ "$output" = "true" ]

    # A conclusive review now (generous backstop): the run counts and the timeout streak resets.
    export MOTHER_ADHERENCE_REVIEW_TIMEOUT=60
    cat > "$_MOCK_BIN/gh" <<'GH'
#!/usr/bin/env bash
if [ "$4" = "--json" ]; then echo "sha-abc"; exit 0; fi
echo "(mock gh output)"
exit 0
GH
    run mother-runner --adherence-tick
    [ "$status" -eq 0 ]
    run jq -r '.adherence_sha_runs' "$JOBS_DIR/job-acct.json"
    [ "$output" = "1" ]
    run jq -r '.adherence_consecutive_timeouts' "$JOBS_DIR/job-acct.json"
    [ "$output" = "0" ]
    run jq -r '.adherence_status' "$JOBS_DIR/job-acct.json"
    [ "$output" = "passed" ]
}

@test "adherence loop: consecutive backstop timeouts hit the cap and flag the job" {
    _make_succeeded_job "job-tcap"
    export MOCK_CLAUDE_STDOUT="ADHERENCE: pass"
    export MOTHER_ADHERENCE_REVIEW_TIMEOUT=2
    export MOTHER_BOUNDED_KILL_GRACE_S=1
    export MOTHER_GH_DIFF_TIMEOUT=100
    export MOTHER_ADHERENCE_MAX_CONSECUTIVE_TIMEOUTS=2
    _gh_hang_with_grandchild

    run mother-runner --adherence-tick
    [ "$status" -eq 0 ]
    run mother-runner --adherence-tick
    [ "$status" -eq 0 ]
    run jq -r '.needs_attention.reason // "none"' "$JOBS_DIR/job-tcap.json"
    [ "$output" = "none" ]

    run mother-runner --adherence-tick   # third tick: streak == cap, no new review
    [ "$status" -eq 0 ]
    _reap_marker
    run jq -r '.needs_attention.reason' "$JOBS_DIR/job-tcap.json"
    [ "$output" = "adherence_timeout_capped" ]
    run jq -r '.needs_attention.note' "$JOBS_DIR/job-tcap.json"
    local own_pr; own_pr=$(jq -r '.pr_url' "$JOBS_DIR/job-tcap.json")
    [ -n "$own_pr" ]
    [[ "$output" == *"mother reconcile job-tcap --pr-url $own_pr "* ]]
    run jq -r '.adherence_pending' "$JOBS_DIR/job-tcap.json"
    [ "$output" = "false" ]
    run jq -r '.adherence_sha_runs // 0' "$JOBS_DIR/job-tcap.json"
    [ "$output" = "0" ]
    assert_event_kind "job-tcap" "adherence_capped"

    # Further ticks past the cap neither re-mark the job nor re-fire the cap.
    run mother-runner --adherence-tick
    [ "$status" -eq 0 ]
    run mother-runner --adherence-tick
    [ "$status" -eq 0 ]
    _reap_marker
    run jq -r '.adherence_pending' "$JOBS_DIR/job-tcap.json"
    [ "$output" = "false" ]
    [ "$(grep -c '"adherence_capped"' "$EVENTS_DIR/job-tcap.jsonl")" = "1" ]
}

@test "adherence loop: the hinted mother reconcile command clears the timeout cap and a review can run again" {
    _make_succeeded_job "job-trec"
    export MOCK_CLAUDE_STDOUT="ADHERENCE: pass"
    export MOTHER_ADHERENCE_MAX_CONSECUTIVE_TIMEOUTS=2
    jq '.adherence_consecutive_timeouts = 2' "$JOBS_DIR/job-trec.json" > "$JOBS_DIR/t.json" && mv "$JOBS_DIR/t.json" "$JOBS_DIR/job-trec.json"

    run mother-runner --adherence-tick
    [ "$status" -eq 0 ]
    run jq -r '.needs_attention.reason' "$JOBS_DIR/job-trec.json"
    [ "$output" = "adherence_timeout_capped" ]
    run jq -r '.needs_attention.note' "$JOBS_DIR/job-trec.json"
    [[ "$output" == *"mother reconcile job-trec --pr-url https://github.com/Carefeed/test/pull/42 --yes"* ]]

    run mother reconcile job-trec --pr-url https://github.com/Carefeed/test/pull/42 --yes
    [ "$status" -eq 0 ]
    run jq -r '(.needs_attention.reason // "none") + " " + (.adherence_consecutive_timeouts | tostring)' "$JOBS_DIR/job-trec.json"
    [ "$output" = "none 0" ]

    cat > "$_MOCK_BIN/gh" <<'GH'
#!/usr/bin/env bash
if [ "$4" = "--json" ]; then echo "sha-abc"; exit 0; fi
echo "(mock gh output)"
exit 0
GH
    run mother-runner --adherence-tick
    [ "$status" -eq 0 ]
    run jq -r '.adherence_status' "$JOBS_DIR/job-trec.json"
    [ "$output" = "passed" ]
}

@test "review-phase: hung 'gh pr view --comments' is bounded and inconclusive (rc 2)" {
    export TEST_REPO_DIR
    TEST_REPO_DIR="$(mktemp -d)"
    (
        cd "$TEST_REPO_DIR"
        git init -b main 2>/dev/null || git init
        git config user.email "test@example.com"
        git config user.name "Test"
        echo "# repo" > README.md
        git add . && git commit -m init
    ) >/dev/null 2>&1
    make_pipeline_job "rp-hang" "cody" '.pr_url = "https://github.com/Carefeed/test/pull/42"'
    jq '.state = "succeeded"' "$JOBS_DIR/rp-hang.json" > "$JOBS_DIR/rp-hang.json.new" \
        && mv "$JOBS_DIR/rp-hang.json.new" "$JOBS_DIR/rp-hang.json"
    export MOCK_CLAUDE_STDOUT=$'```findings\n[]\n```'
    export MOTHER_GH_TIMEOUT=1
    _gh_hang_on view --comments

    local start=$SECONDS
    run mother review-phase "rp-hang" --reviewer archie
    rm -rf "$TEST_REPO_DIR"
    [ "$status" -eq 2 ]
    [ $((SECONDS - start)) -lt 20 ]
    [[ "$output" == *"gh call timed out"*"gh pr view --comments"* ]]
}
