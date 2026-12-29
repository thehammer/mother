#!/usr/bin/env bats
# deliverable_local.bats — `deliverable: local` plans: the product lives outside
# the repo, so there is no commit, no push and no PR.
#
# Contract under test:
#   mother add            accepts `deliverable: pr|local`; rejects anything else, and local + no_pr / pipeline
#   mother-run-job        a local job succeeds on "final result reports success AND repo untouched"
#   failure routing       local failures that mean "the work finished" are held, never reconciled or escalated
#   adherence review      a local job is reviewed without a PR; a fail goes to a human, never to automatic rework
#   teardown / deps       a succeeded local job with no pr_url is releasable and satisfies dependents

load 'test_helper'
load 'gh_mock'

MOTHER_RUN_JOB="$_BIN_DIR/mother-run-job"

setup() {
    setup_mother_env
    export MOTHER_ESCALATION_ENABLED=1
    unset MOTHER_RECONCILE_ENABLED
    export MOTHER_POSTURE_ENABLED=0
    gh_mock_install
    export FAKE_REPO="$MOTHER_ROOT/testrepo"
    git init -q "$FAKE_REPO"
    export MOCK_CLAUDE_ARGS_FILE="$MOTHER_ROOT/mock-claude-args"
    export MOCK_CLAUDE_STDIN_FILE="$MOTHER_ROOT/mock-claude-stdin"
}

teardown() {
    teardown_mother_env
}

# ===========================================================================
# mother add
# ===========================================================================

_dl_plan() {   # _dl_plan <path> <extra top-level yaml lines>
    local dest="$1" extra="${2:-}"
    make_plan_with_config "$dest" "${extra:+$extra
}suggested_config:
  cody:
    model: sonnet
    effort: medium
    rationale: \"Standard work.\"
  redd:
    model: sonnet
    effort: medium
    rationale: \"Standard tests.\"
  marty:
    model: sonnet
    effort: medium
    rationale: \"Standard refactor.\"
  perri:
    model: sonnet
    effort: medium
    rationale: \"Standard review.\""
}

_dl_add() {    # _dl_add <plan>
    run mother add --plan-file "$1" --repo testrepo --repo-path "$FAKE_REPO" --branch feature/test
}

@test "deliverable_local: add with 'deliverable: local' stores deliverable=local on the job" {
    _dl_plan "$MOTHER_ROOT/plan.md" "deliverable: local"
    _dl_add "$MOTHER_ROOT/plan.md"
    [ "$status" -eq 0 ]
    assert_job_field "$output" '.deliverable' "local"
}

@test "deliverable_local: add without the key, or with 'deliverable: pr', leaves the job JSON without a deliverable key" {
    _dl_plan "$MOTHER_ROOT/plan1.md"
    _dl_add "$MOTHER_ROOT/plan1.md"
    [ "$status" -eq 0 ]
    jq -e 'has("deliverable") | not' "$JOBS_DIR/$output.json" >/dev/null

    _dl_plan "$MOTHER_ROOT/plan2.md" "deliverable: pr"
    _dl_add "$MOTHER_ROOT/plan2.md"
    [ "$status" -eq 0 ]
    jq -e 'has("deliverable") | not' "$JOBS_DIR/$output.json" >/dev/null
}

@test "deliverable_local: add rejects an unknown deliverable value" {
    _dl_plan "$MOTHER_ROOT/plan.md" "deliverable: banana"
    _dl_add "$MOTHER_ROOT/plan.md"
    [ "$status" -ne 0 ]
    [[ "$output" == *"deliverable must be 'pr' or 'local'"* ]]
    [ -z "$(ls "$JOBS_DIR"/*.json 2>/dev/null)" ]
}

@test "deliverable_local: add rejects deliverable local combined with no_pr: true" {
    _dl_plan "$MOTHER_ROOT/plan.md" "deliverable: local
no_pr: true"
    _dl_add "$MOTHER_ROOT/plan.md"
    [ "$status" -ne 0 ]
    [[ "$output" == *"cannot be combined with no_pr"* ]]
}

@test "deliverable_local: add rejects deliverable local combined with a pipeline plan" {
    _dl_plan "$MOTHER_ROOT/plan.md" "deliverable: local
pipeline:
  enabled: true
  reviewers:
    - perri
  cycle_cap: 3"
    _dl_add "$MOTHER_ROOT/plan.md"
    [ "$status" -ne 0 ]
    [[ "$output" == *"deliverable"* ]]
    [ -z "$(ls "$JOBS_DIR"/*.json 2>/dev/null)" ]
}

@test "deliverable_local: no_pr: true alone is still accepted and carries no deliverable key" {
    _dl_plan "$MOTHER_ROOT/plan.md" "no_pr: true"
    _dl_add "$MOTHER_ROOT/plan.md"
    [ "$status" -eq 0 ]
    assert_job_field "$output" '.no_pr' "true"
    jq -e 'has("deliverable") | not' "$JOBS_DIR/$output.json" >/dev/null
}

# ===========================================================================
# End of run: _verify_artifact_or_fail on a local job (unit level)
# ===========================================================================

# Real repo + bare origin + worktree on <branch> based on <base>.
_ld_make_repo_and_worktree() {
    local repo_dir="$1" bare_dir="$2" wt_dir="$3" branch="$4" base_branch="$5"
    git init -q --bare "$bare_dir"
    git init -q "$repo_dir"
    git -C "$repo_dir" config user.email "test@test.com"
    git -C "$repo_dir" config user.name "Test"
    git -C "$repo_dir" remote add origin "$bare_dir"
    git -C "$repo_dir" commit -q --allow-empty -m init
    git -C "$repo_dir" branch -M "$base_branch"
    git -C "$repo_dir" push -q origin "$base_branch"
    git -C "$repo_dir" worktree add -q -b "$branch" "$wt_dir" "$base_branch"
    git -C "$wt_dir" config user.email "test@test.com"
    git -C "$wt_dir" config user.name "Test"
}

# Bind the globals and the small job-file wrappers _verify_artifact_or_fail relies on.
_ld_bind_context() {
    id="$1"; branch="$2"; base_ref="$3"; isolation="$4"; work_dir="$5"
    job_file="$JOBS_DIR/$id.json"
    unset _ld_snapshot_done _ld_state _ld_commits_ahead _ld_uncommitted _ld_sample _ld_summary
    iso_now() { date -u +%Y-%m-%dT%H:%M:%S.000Z; }
    _atomic_write() {
        local _target="$1" content="$2" tmp="${1}.tmp.$$"
        printf '%s' "$content" > "$tmp" && mv "$tmp" "$_target"
    }
    _with_lock() { local target="$1"; shift; "$@"; }
    _append_line() { printf '%s\n' "$2" >> "$1"; }
    _append_event() {
        local kind="$1" detail="${2:-}"
        [ -z "$detail" ] && detail='{}'
        local ev
        ev=$(jq -nc --arg ts "$(iso_now)" --arg kind "$kind" --argjson detail "$detail" \
            '{ts: $ts, kind: $kind, detail: $detail}')
        _append_line "$EVENTS_DIR/$id.jsonl" "$ev"
    }
    _job_update() {
        local filter="$1"
        local merged; merged=$(jq "$filter" "$job_file") || return 1
        _atomic_write "$job_file" "$merged"
    }
    _transition() {
        local new="$1" detail="${2:-}"
        [ -z "$detail" ] && detail='{}'
        _job_update ".state = \"$new\""
        _append_event "$new" "$detail"
    }
}

# A local job on a fresh worktree. Sets wt_dir. Usage: _ld_local_job <id> [base_ref]
_ld_local_job() {
    local jid="$1" base="${2:-main}"
    wt_dir="$MOTHER_ROOT/ld-wt-$jid"
    _ld_make_repo_and_worktree "$MOTHER_ROOT/ld-repo-$jid" "$MOTHER_ROOT/ld-bare-$jid.git" "$wt_dir" "feature/$jid" "main"
    make_job "$jid" "running" \
        ".deliverable = \"local\" | .branch = \"feature/$jid\" | .base_ref = \"$base\" | .isolation = \"worktree\" | .work_dir = \"$wt_dir\""
    _ld_bind_context "$jid" "feature/$jid" "$base" "worktree" "$wt_dir"
    pr_url=""
}

# Write a worker log whose final line is a stream-json result event.
# Usage: _ld_log <json-result-event|none>
_ld_log() {
    log_path="$MOTHER_ROOT/ld-worker.log"
    log_offset_at_spawn=0
    {
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"working"}]}}'
        [ "$1" = "none" ] || echo "$1"
    } > "$log_path"
}

_LD_OK='{"type":"result","subtype":"success","is_error":false,"result":"Rendered 12 tracks to ~/Music/pack"}'

# The reason of the job's `failed` event ('' if none).
_ld_failed_reason() {
    jq -r 'select(.kind=="failed") | .detail.reason' "$EVENTS_DIR/$1.jsonl" 2>/dev/null | tail -1
}

_ld_load() {
    SOURCE_ONLY=1 source "$MOTHER_RUN_JOB" 2>/dev/null || true
}

@test "deliverable_local: clean worktree, zero commits and a successful result passes without a PR and records the summary" {
    _ld_load
    _ld_local_job "ld-ok"
    _ld_log "$_LD_OK"

    run _verify_artifact_or_fail
    [ "$status" -eq 0 ]
    assert_job_field "ld-ok" '.state' "running"
    assert_event_kind "ld-ok" "local_deliverable"
    local ev_summary
    ev_summary=$(jq -r 'select(.kind=="local_deliverable") | .detail.summary' "$EVENTS_DIR/ld-ok.jsonl")
    [[ "$ev_summary" == "Rendered 12 tracks to ~/Music/pack"* ]]
    [ -z "$(_ld_failed_reason ld-ok)" ]

    # _ld_summary is a global the caller reads; `run` hides it in a subshell, so call directly.
    _ld_bind_context "ld-ok" "feature/ld-ok" "main" "worktree" "$wt_dir"
    _verify_artifact_or_fail
    [[ "$_ld_summary" == "Rendered 12 tracks to ~/Music/pack"* ]]
}

@test "deliverable_local: an untracked file in the worktree fails local_deliverable_touched_repo" {
    _ld_load
    _ld_local_job "ld-dirty"
    _ld_log "$_LD_OK"
    echo stray > "$wt_dir/stray.txt"

    run _verify_artifact_or_fail
    [ "$status" -eq 1 ]
    assert_job_field "ld-dirty" '.state' "failed"
    [ "$(_ld_failed_reason ld-dirty)" = "local_deliverable_touched_repo" ]
    [ "$(jq -r 'select(.kind=="failed") | .detail.uncommitted_files' "$EVENTS_DIR/ld-dirty.jsonl")" -gt 0 ]
}

@test "deliverable_local: a modified tracked file in the worktree fails local_deliverable_touched_repo" {
    _ld_load
    _ld_local_job "ld-mod"
    echo v1 > "$wt_dir/tracked.txt"
    git -C "$wt_dir" add tracked.txt
    git -C "$wt_dir" commit -q -m "tracked on base"
    # Re-base the notion of "base" onto this commit so the commit itself is not counted.
    git -C "$wt_dir" branch -f basepoint HEAD
    _ld_bind_context "ld-mod" "feature/ld-mod" "basepoint" "worktree" "$wt_dir"
    echo v2 > "$wt_dir/tracked.txt"
    _ld_log "$_LD_OK"

    run _verify_artifact_or_fail
    [ "$status" -eq 1 ]
    [ "$(_ld_failed_reason ld-mod)" = "local_deliverable_touched_repo" ]
    [ "$(jq -r 'select(.kind=="failed") | .detail.uncommitted_files' "$EVENTS_DIR/ld-mod.jsonl")" -gt 0 ]
}

@test "deliverable_local: a commit ahead of base fails local_deliverable_touched_repo" {
    _ld_load
    _ld_local_job "ld-commit"
    git -C "$wt_dir" commit -q --allow-empty -m "should not have committed"
    _ld_log "$_LD_OK"

    run _verify_artifact_or_fail
    [ "$status" -eq 1 ]
    assert_job_field "ld-commit" '.state' "failed"
    [ "$(_ld_failed_reason ld-commit)" = "local_deliverable_touched_repo" ]
    [ "$(jq -r 'select(.kind=="failed") | .detail.local_commits_ahead_of_base' "$EVENTS_DIR/ld-commit.jsonl")" -gt 0 ]
}

@test "deliverable_local: a captured pr_url fails local_deliverable_touched_repo even with a clean tree" {
    _ld_load
    _ld_local_job "ld-haspr"
    _ld_log "$_LD_OK"
    pr_url="https://github.com/Carefeed/test/pull/7"

    run _verify_artifact_or_fail
    [ "$status" -eq 1 ]
    assert_job_field "ld-haspr" '.state' "failed"
    [ "$(_ld_failed_reason ld-haspr)" = "local_deliverable_touched_repo" ]
}

@test "deliverable_local: a commit on the job branch ref fails even when HEAD was left elsewhere" {
    _ld_load
    _ld_local_job "ld-elsewhere"
    git -C "$wt_dir" commit -q --allow-empty -m "should not have committed"
    git -C "$wt_dir" checkout -q --detach main
    _ld_log "$_LD_OK"

    run _verify_artifact_or_fail
    [ "$status" -eq 1 ]
    [ "$(_ld_failed_reason ld-elsewhere)" = "local_deliverable_touched_repo" ]
}

@test "deliverable_local: no result event at all fails local_deliverable_no_result" {
    _ld_load
    _ld_local_job "ld-nores"
    _ld_log none

    run _verify_artifact_or_fail
    [ "$status" -eq 1 ]
    assert_job_field "ld-nores" '.state' "failed"
    [ "$(_ld_failed_reason ld-nores)" = "local_deliverable_no_result" ]
}

@test "deliverable_local: error results (is_error, error_max_turns, api_error_status) fail local_deliverable_no_result" {
    _ld_load
    local n=0 ev
    for ev in \
        '{"type":"result","subtype":"success","is_error":true,"result":"boom"}' \
        '{"type":"result","subtype":"error_max_turns","is_error":false,"result":"ran out"}' \
        '{"type":"result","subtype":"success","is_error":false,"api_error_status":429,"result":"slow down"}'
    do
        n=$((n + 1))
        _ld_local_job "ld-err$n"
        _ld_log "$ev"
        run _verify_artifact_or_fail
        [ "$status" -eq 1 ]
        assert_job_field "ld-err$n" '.state' "failed"
        [ "$(_ld_failed_reason "ld-err$n")" = "local_deliverable_no_result" ]
    done
}

@test "deliverable_local: an unresolvable base_ref fails closed as local_deliverable_check_indeterminate" {
    _ld_load
    _ld_local_job "ld-indet" "nonexistent-base-ref"
    _ld_log "$_LD_OK"

    run _verify_artifact_or_fail
    [ "$status" -eq 1 ]
    assert_job_field "ld-indet" '.state' "failed"
    [ "$(_ld_failed_reason ld-indet)" = "local_deliverable_check_indeterminate" ]
}

@test "deliverable_local: the post-run snapshot is taken once, so a later change does not alter the verdict" {
    _ld_load
    _ld_local_job "ld-snap"
    _ld_log "$_LD_OK"

    _local_deliverable_snapshot
    [ "$_ld_state" = "ok" ]
    [ "$_ld_uncommitted" = "0" ]
    [ "$_ld_commits_ahead" = "0" ]

    # e.g. the main-dir restore or anything else touching the tree after the snapshot
    echo late > "$wt_dir/late.txt"
    git -C "$wt_dir" add late.txt && git -C "$wt_dir" commit -q -m late

    run _verify_artifact_or_fail
    [ "$status" -eq 0 ]
    [ -z "$(_ld_failed_reason ld-snap)" ]
}

@test "deliverable_local: a no_pr job with zero commits still fails no_commits_on_branch" {
    _ld_load
    wt_dir="$MOTHER_ROOT/ld-wt-np"
    _ld_make_repo_and_worktree "$MOTHER_ROOT/ld-repo-np" "$MOTHER_ROOT/ld-bare-np.git" "$wt_dir" "feature/np" "main"
    make_job "ld-np" "running" \
        ".no_pr = true | .branch = \"feature/np\" | .base_ref = \"main\" | .isolation = \"worktree\" | .work_dir = \"$wt_dir\""
    _ld_bind_context "ld-np" "feature/np" "main" "worktree" "$wt_dir"
    pr_url=""
    _ld_log "$_LD_OK"

    run _verify_artifact_or_fail
    [ "$status" -eq 1 ]
    [ "$(_ld_failed_reason ld-np)" = "no_commits_on_branch" ]
}

@test "deliverable_local: a plain job without a PR or push still fails no_pr_no_push" {
    _ld_load
    wt_dir="$MOTHER_ROOT/ld-wt-plain"
    _ld_make_repo_and_worktree "$MOTHER_ROOT/ld-repo-plain" "$MOTHER_ROOT/ld-bare-plain.git" "$wt_dir" "feature/plain" "main"
    git -C "$wt_dir" commit -q --allow-empty -m "work, never pushed"
    make_job "ld-plain" "running" \
        ".branch = \"feature/plain\" | .base_ref = \"main\" | .isolation = \"worktree\" | .work_dir = \"$wt_dir\""
    _ld_bind_context "ld-plain" "feature/plain" "main" "worktree" "$wt_dir"
    pr_url=""
    _ld_log "$_LD_OK"

    run _verify_artifact_or_fail
    [ "$status" -eq 1 ]
    [ "$(_ld_failed_reason ld-plain)" = "no_pr_no_push" ]
}

# ===========================================================================
# Failure routing
# ===========================================================================

_ld_class() { bash -c "source '$_LIB_DIR/failure-route.sh'; mother_failure_class $*"; }

@test "deliverable_local: failure class is hold for finished-or-invisible-work reasons on a local job" {
    local r
    for r in no_pr_no_push nonzero_exit_after_result no_commits_on_branch \
             local_deliverable_touched_repo local_deliverable_no_result local_deliverable_check_indeterminate; do
        run _ld_class "$r" local
        [ "$status" -eq 0 ]
        [ "$output" = "hold" ]
    done
}

@test "deliverable_local: non-local jobs keep their class for those reasons" {
    run _ld_class no_pr_no_push pr
    [ "$output" = "reconcile_then_hold" ]
    run _ld_class no_pr_no_push
    [ "$output" = "reconcile_then_hold" ]
    run _ld_class local_deliverable_touched_repo
    [ "$output" = "escalate" ]
}

@test "deliverable_local: a local job keeps the ordinary class for reasons meaning the worker did not finish" {
    run _ld_class max_turns local
    [ "$output" = "escalate" ]
    run _ld_class claude_exit_nonzero local
    [ "$output" = "escalate" ]
    run _ld_class rate_limited local
    [ "$output" = "backoff" ]
    run _ld_class worktree_create_failed local
    [ "$output" = "retry_once" ]
}

_ld_failed_local_job() {   # <id> <reason>
    make_job "$1" "failed" '
        .deliverable = "local"
        | .failure_reason = "'"$2"'"
        | .branch = "feature/'"$1"'"
        | .base_ref = "main"
        | .repo_path = "/nonexistent/ld-'"$1"'"
        | .work_dir = "/nonexistent/ld-'"$1"'"
        | .finished_at = "2026-09-01T00:00:00Z"'
}

_ld_assert_held_untouched() {
    local id="$1"
    assert_job_field "$id" '.state' "awaiting"
    assert_job_field "$id" '.activity' "operator_hold"
    assert_job_field "$id" '.escalation_count' "0"
    assert_job_field "$id" '.current_tier' "tier_0"
    ! grep -q '"kind":"escalated"' "$EVENTS_DIR/$id.jsonl"
    ! grep -q '"kind":"reconcil' "$EVENTS_DIR/$id.jsonl"
    local q; q=$(jq -r '.question // ""' "$JOBS_DIR/$id.json")
    [[ "$q" == *"$id"* ]]
    [[ "$q" == *"mother resume"* ]]
}

@test "deliverable_local: route-failure holds a local job that touched the repo, with no escalation or reconcile" {
    _ld_failed_local_job "ld-rf1" "local_deliverable_touched_repo"
    run mother route-failure "ld-rf1"
    [ "$status" -eq 0 ]
    _ld_assert_held_untouched "ld-rf1"
}

@test "deliverable_local: route-failure holds a local job that failed no_pr_no_push, with no escalation or reconcile" {
    _ld_failed_local_job "ld-rf2" "no_pr_no_push"
    run mother route-failure "ld-rf2"
    [ "$status" -eq 0 ]
    _ld_assert_held_untouched "ld-rf2"
}

@test "deliverable_local: the runner's auto-escalate pass never readies or escalates a failed local job" {
    _ld_failed_local_job "ld-tick" "no_pr_no_push"
    run mother-runner --auto-escalate-tick
    [ "$status" -eq 0 ]
    local st; st=$(jq -r '.state' "$JOBS_DIR/ld-tick.json")
    [ "$st" != "ready" ]
    assert_job_field "ld-tick" '.escalation_count' "0"
    assert_job_field "ld-tick" '.current_tier' "tier_0"
    ! grep -q '"kind":"escalated"' "$EVENTS_DIR/ld-tick.jsonl" 2>/dev/null

    # And with routing disabled (the legacy reconcile-then-escalate path) it still stays put.
    _ld_failed_local_job "ld-tick2" "no_pr_no_push"
    MOTHER_FAILURE_ROUTING_ENABLED=0 run mother-runner --auto-escalate-tick
    [ "$status" -eq 0 ]
    assert_job_field "ld-tick2" '.state' "failed"
    assert_job_field "ld-tick2" '.escalation_count' "0"
}

# ===========================================================================
# Adherence review
# ===========================================================================

_ld_succeeded_job() {   # <id> [local|pr]
    local id="$1" kind="${2:-local}" extra="."
    [ "$kind" = "local" ] && extra='.deliverable = "local"'
    make_job "$id" "succeeded" "$extra"' | .adherence_attempts = 0 | .adherence_status = null | .adherence_pending = null
        | .suggested_config = {"cody":{"model":"sonnet","effort":"medium","rationale":"t"},"redd":{"model":"sonnet","effort":"medium","rationale":"t"},"marty":{"model":"sonnet","effort":"medium","rationale":"t"},"perri":{"model":"sonnet","effort":"medium","rationale":"t"}}'
    local plan="$EVENTS_DIR/$id-plan.md"
    printf '# Plan\n\n## Acceptance criteria\n- Render a pack to ~/Music/pack.\n' > "$plan"
    local merged
    merged=$(jq --arg p "$plan" '.plan_path = $p' "$JOBS_DIR/$id.json") && printf '%s' "$merged" > "$JOBS_DIR/$id.json"
}

@test "deliverable_local: adherence-review accepts a succeeded local job with no pr_url; a non-local one still dies" {
    _ld_succeeded_job "ld-ad0" local
    export MOCK_CLAUDE_STDOUT=$'ADHERENCE: pass\nNOTES:\nFine.'
    run mother adherence-review "ld-ad0"
    [ "$status" -eq 0 ]

    _ld_succeeded_job "ld-ad0b" pr
    run mother adherence-review "ld-ad0b"
    [ "$status" -ne 0 ]
    [[ "$output" == *"has no pr_url"* ]]
}

@test "deliverable_local: a PASS verdict on a local job records passed and leaves it succeeded" {
    _ld_succeeded_job "ld-adp"
    export MOCK_CLAUDE_STDOUT=$'ADHERENCE: pass\nNOTES:\nAll good.'
    run mother adherence-review "ld-adp"
    [ "$status" -eq 0 ]
    assert_job_field "ld-adp" '.adherence_status' "passed"
    assert_job_field "ld-adp" '.state' "succeeded"
}

@test "deliverable_local: the review prompt for a local job says it is a local deliverable" {
    _ld_succeeded_job "ld-adprompt"
    export MOCK_CLAUDE_STDOUT=$'ADHERENCE: pass\nNOTES:\nOk.'
    run mother adherence-review "ld-adprompt"
    [ "$status" -eq 0 ]
    cat "$MOCK_CLAUDE_ARGS_FILE" "$MOCK_CLAUDE_STDIN_FILE" 2>/dev/null | grep -qi "deliverable: local"
}

@test "deliverable_local: a first adherence FAIL on a local job blocks for a human instead of starting rework" {
    _ld_succeeded_job "ld-adf"
    export MOCK_CLAUDE_STDOUT=$'ADHERENCE: fail\nNOTES:\nThe pack is missing the liner notes.'
    run mother adherence-review "ld-adf"
    [ "$status" -eq 1 ]

    assert_job_field "ld-adf" '.state' "awaiting"
    assert_job_field "ld-adf" '.activity' "adherence_blocked"
    assert_job_field "ld-adf" '.paused_reason' "adherence_blocked"
    assert_job_field "ld-adf" '.adherence_status' "blocked_for_human"
    [[ "$(jq -r '.adherence_notes' "$JOBS_DIR/ld-adf.json")" == *"liner notes"* ]]
    local q; q=$(jq -r '.question' "$JOBS_DIR/ld-adf.json")
    [[ "$q" == *"liner notes"* ]]
    [[ "$q" == *"mother resume"* ]]

    assert_event_kind "ld-adf" "adherence_reviewed"
    assert_event_kind "ld-adf" "awaiting_input"
    jq -e 'select(.kind=="awaiting_input") | .detail.notes != null and (.detail.summary | length > 0)' \
        "$EVENTS_DIR/ld-adf.jsonl" >/dev/null
    ! grep -q '"kind":"adherence_rework_kicked"' "$EVENTS_DIR/ld-adf.jsonl"
}

@test "deliverable_local: contrast, a first adherence FAIL on a PR job still re-queues cody_rework" {
    make_job "ld-adpr" "succeeded" '.pr_url = "https://github.com/Carefeed/test/pull/42" | .adherence_attempts = 0 | .adherence_status = null
        | .suggested_config = {"cody":{"model":"sonnet","effort":"medium","rationale":"t"},"redd":{"model":"sonnet","effort":"medium","rationale":"t"},"marty":{"model":"sonnet","effort":"medium","rationale":"t"},"perri":{"model":"sonnet","effort":"medium","rationale":"t"}}'
    printf '# Plan\n' > "$EVENTS_DIR/ld-adpr-plan.md"
    merged=$(jq --arg p "$EVENTS_DIR/ld-adpr-plan.md" '.plan_path = $p' "$JOBS_DIR/ld-adpr.json") && printf '%s' "$merged" > "$JOBS_DIR/ld-adpr.json"
    export MOCK_CLAUDE_STDOUT=$'ADHERENCE: fail\nNOTES:\nDrifted.'
    run mother adherence-review "ld-adpr"
    [ "$status" -ne 0 ]
    assert_job_field "ld-adpr" '.state' "ready"
    assert_job_field "ld-adpr" '.activity' "cody_rework"
}

@test "deliverable_local: the adherence loop marks a succeeded local job pending, and a failed review does not requeue it" {
    _ld_succeeded_job "ld-loop"
    export MOCK_CLAUDE_STDOUT=$'ADHERENCE: fail\nNOTES:\nIncomplete.'
    run mother-runner --adherence-tick
    [ "$status" -eq 0 ]

    assert_job_field "ld-loop" '.adherence_pending' "false"
    assert_job_field "ld-loop" '.state' "awaiting"
    assert_job_field "ld-loop" '.activity' "adherence_blocked"
    ! grep -q '"kind":"adherence_rework_kicked"' "$EVENTS_DIR/ld-loop.jsonl"
}

@test "deliverable_local: the adherence loop still ignores a succeeded non-local job without a PR" {
    make_job "ld-loop-pr" "succeeded" '.adherence_attempts = 0'
    run mother-runner --adherence-tick
    [ "$status" -eq 0 ]
    [ "$(jq -r '.adherence_pending // false' "$JOBS_DIR/ld-loop-pr.json")" != "true" ]
}

# ===========================================================================
# Teardown and dependencies
# ===========================================================================

@test "deliverable_local: teardown gate proceeds for a succeeded local job with no pr_url, never calling gh" {
    local wd="$MOTHER_ROOT/ld-td-wt"; mkdir -p "$wd"
    local facts
    facts=$(jq -nc --arg wd "$wd" '{id:"ld-td", repo:"testrepo", repo_path:"", branch:"b", work_dir:$wd,
        isolation:"worktree", pr_url:null, state:"succeeded", no_pr:false, deliverable:"local", events_path:""}')
    run bash -c "source '$_LIB_DIR/state.sh'; source '$_LIB_DIR/worktree.sh'; [ -r '$_LIB_DIR/prdetect.sh' ] && source '$_LIB_DIR/prdetect.sh'; source '$_LIB_DIR/teardown.sh'; _teardown_gate '$facts'"
    [ "$status" -eq 0 ]
    [ "$output" = "proceed:local_deliverable" ]
    [ ! -s "$MOTHER_ROOT/mock-gh-calls" ]
}

@test "deliverable_local: a succeeded local dependency with no pr_url satisfies the dependency gate" {
    make_job "ld-dep" "succeeded" '.deliverable = "local"'
    run bash -c "set -u; source '$_LIB_DIR/state.sh'; _dep_gate ld-dep"
    [ "$status" -eq 0 ]
    [ "$output" = "satisfied" ]

    make_job "ld-dep-pr" "succeeded"
    run bash -c "set -u; source '$_LIB_DIR/state.sh'; _dep_gate ld-dep-pr"
    [ "$output" = "blocked:dep_no_pr_url" ]
}
