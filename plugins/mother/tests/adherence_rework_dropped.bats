#!/usr/bin/env bats
# adherence_rework_dropped.bats — a queued adherence rework (ready [cody_rework]) is dropped, not
# dispatched, once its PR is merged or closed; a failed review is surfaced with a one-line summary.
#
#   * dispatch guard: MERGED/CLOSED PR -> job `succeeded`, activity cleared, nothing spawned,
#     `adherence_rework_dropped {reason, pr_url, verdict, notes}` (notes kept);
#   * OPEN PR, or gh failing/missing -> dispatched as before (fail open);
#   * merge-time sweep (`--rework-sweep-tick`) drops a queued rework without dispatch;
#   * a failed review's `ready` event carries `reason: adherence_rework`, `adherence_status` and a
#     summary of at most 200 characters.

load 'test_helper'

_URL="https://github.com/Carefeed/test/pull/7"

setup() {
    setup_mother_env
    export MOTHER_NOTIFY_TRANSPORT=none MOTHER_POSTURE_ENABLED=0 MOTHER_CONCURRENCY=2
    _FAKE_BIN="$MOTHER_ROOT/fake-bin"; mkdir -p "$_FAKE_BIN"
    cat > "$_FAKE_BIN/mother-run-job" <<EOF2
#!/usr/bin/env bash
echo "\$*" >> "$MOTHER_ROOT/run-job-calls"
exit 0
EOF2
    chmod +x "$_FAKE_BIN/mother-run-job"
    REPO="$MOTHER_ROOT/some-repo"; mkdir -p "$REPO"
    _gh_state OPEN
}

teardown() { teardown_mother_env; }

_gh_state() {
    cat > "$_MOCK_BIN/gh" <<GH
#!/usr/bin/env bash
if [ "\${1:-}" = "pr" ] && [ "\${2:-}" = "view" ]; then echo "$1"; exit 0; fi
exit 0
GH
    chmod +x "$_MOCK_BIN/gh"
}

_rework_job() {
    make_job "$1" ready ".repo_path = \"$REPO\" | .activity = \"cody_rework\" | .pr_url = \"$_URL\" | .adherence_status = \"failed_first\" | .adherence_notes = \"Missed the foo requirement.\" | .created_at = \"2026-12-01T00:00:00Z\""
    printf '%s\n' '{"ts":"2026-12-01T00:00:01Z","kind":"adherence_reviewed","detail":{"verdict":"fail","notes":"Missed the foo requirement.","attempts":1,"status":"failed_first"}}' >> "$EVENTS_DIR/$1.jsonl"
}

_tick() { MOTHER_BIN_DIR="$_FAKE_BIN" mother-runner --dispatch-tick 3>&- >/dev/null 2>&1 || true; }

_assert_dropped() {
    local id="$1" reason="$2"
    run jq -r '.state' "$JOBS_DIR/$id.json"; [ "$output" = "succeeded" ]
    run jq -r '.activity // "none"' "$JOBS_DIR/$id.json"; [ "$output" = "none" ]
    [ ! -s "$MOTHER_ROOT/run-job-calls" ]
    run jq -sr '[.[] | select(.kind == "adherence_rework_dropped")] | last | .detail | "\(.reason)|\(.pr_url)|\(.verdict)|\(.notes)"' "$EVENTS_DIR/$id.jsonl"
    [ "$output" = "$reason|$_URL|fail|Missed the foo requirement." ]
}

@test "dispatch: rework whose PR was merged is dropped, not dispatched" {
    _rework_job rw-merged
    _gh_state MERGED
    _tick
    _assert_dropped rw-merged pr_merged
}

@test "dispatch: rework whose PR was closed is dropped, not dispatched" {
    _rework_job rw-closed
    _gh_state CLOSED
    _tick
    _assert_dropped rw-closed pr_closed
}

@test "dispatch: rework on a still-open PR dispatches as before" {
    _rework_job rw-open
    _tick
    run jq -r '.state' "$JOBS_DIR/rw-open.json"; [ "$output" = "running" ]
    run grep adherence_rework_dropped "$EVENTS_DIR/rw-open.jsonl"; [ "$status" -ne 0 ]
}

@test "dispatch: gh unavailable fails open and the rework dispatches" {
    _rework_job rw-nogh
    printf '#!/usr/bin/env bash\nexit 1\n' > "$_MOCK_BIN/gh"; chmod +x "$_MOCK_BIN/gh"
    _tick
    run jq -r '.state' "$JOBS_DIR/rw-nogh.json"; [ "$output" = "running" ]
    run grep adherence_rework_dropped "$EVENTS_DIR/rw-nogh.jsonl"; [ "$status" -ne 0 ]
}

@test "dispatch: a ready job that is not a rework is untouched even if its PR is merged" {
    make_job plain ready ".repo_path = \"$REPO\" | .pr_url = \"$_URL\""
    _gh_state MERGED
    _tick
    run jq -r '.state' "$JOBS_DIR/plain.json"; [ "$output" = "running" ]
}

@test "merge-time sweep drops a queued rework without dispatching" {
    _rework_job rw-sweep
    _gh_state MERGED
    run mother-runner --rework-sweep-tick 3>&-
    [ "$status" -eq 0 ]
    _assert_dropped rw-sweep pr_merged
}

@test "merge-time sweep leaves a rework on an open PR queued" {
    _rework_job rw-sweep-open
    run mother-runner --rework-sweep-tick 3>&-
    [ "$status" -eq 0 ]
    run jq -r '.state + "/" + .activity' "$JOBS_DIR/rw-sweep-open.json"
    [ "$output" = "ready/cody_rework" ]
}

@test "a dropped rework is not re-marked adherence_pending" {
    _rework_job rw-nomark
    _gh_state CLOSED
    _tick
    run mother-runner --adherence-tick 3>&-
    run jq -r '.adherence_pending' "$JOBS_DIR/rw-nomark.json"; [ "$output" = "false" ]
    run jq -r '.adherence_status' "$JOBS_DIR/rw-nomark.json"; [ "$output" = "rework_dropped" ]
}

@test "failed review surfaces a ready event with reason and a <=200 char summary" {
    local long; long=$(printf 'x%.0s' $(seq 1 400))
    make_job rw-surf succeeded ".pr_url = \"$_URL\" | .adherence_attempts = 0 | .adherence_status = null | .adherence_pending = null | .suggested_config = {\"cody\":{\"model\":\"sonnet\",\"effort\":\"medium\",\"rationale\":\"t\"},\"redd\":{\"model\":\"sonnet\",\"effort\":\"medium\",\"rationale\":\"t\"},\"marty\":{\"model\":\"sonnet\",\"effort\":\"medium\",\"rationale\":\"t\"},\"perri\":{\"model\":\"sonnet\",\"effort\":\"medium\",\"rationale\":\"t\"}}"
    printf '# Plan\n\n## Target\n- **Repo:** t\n' > "$EVENTS_DIR/rw-surf-plan.md"
    jq --arg p "$EVENTS_DIR/rw-surf-plan.md" '.plan_path = $p' "$JOBS_DIR/rw-surf.json" > "$MOTHER_ROOT/t" && mv "$MOTHER_ROOT/t" "$JOBS_DIR/rw-surf.json"
    export MOCK_CLAUDE_STDOUT="ADHERENCE: fail
NOTES:
$long"
    run mother-runner --adherence-tick 3>&-
    run jq -sr '[.[] | select(.kind == "ready")] | last | .detail | "\(.reason)|\(.adherence_status)|\(.summary | length)"' "$EVENTS_DIR/rw-surf.jsonl"
    [ "$output" = "adherence_rework|failed_first|200" ]
}

@test "failed review summary strips control characters but keeps the text" {
    make_job rw-esc succeeded ".pr_url = \"$_URL\" | .adherence_attempts = 0 | .adherence_status = null | .adherence_pending = null | .suggested_config = {\"cody\":{\"model\":\"sonnet\",\"effort\":\"medium\",\"rationale\":\"t\"},\"redd\":{\"model\":\"sonnet\",\"effort\":\"medium\",\"rationale\":\"t\"},\"marty\":{\"model\":\"sonnet\",\"effort\":\"medium\",\"rationale\":\"t\"},\"perri\":{\"model\":\"sonnet\",\"effort\":\"medium\",\"rationale\":\"t\"}}"
    printf '# Plan\n\n## Target\n- **Repo:** t\n' > "$EVENTS_DIR/rw-esc-plan.md"
    jq --arg p "$EVENTS_DIR/rw-esc-plan.md" '.plan_path = $p' "$JOBS_DIR/rw-esc.json" > "$MOTHER_ROOT/t" && mv "$MOTHER_ROOT/t" "$JOBS_DIR/rw-esc.json"
    export MOCK_CLAUDE_STDOUT=$'ADHERENCE: fail\nNOTES:\nbad \e[31mred\e[0m line\nsecond line'
    run mother-runner --adherence-tick 3>&-
    run jq -sr '[.[] | select(.kind == "ready")] | last | .detail.summary' "$EVENTS_DIR/rw-esc.jsonl"
    [[ "$output" == *"red"* ]]
    [[ "$output" == *"second line"* ]]
    [[ "$output" != *$'\e'* ]]
    [[ "$output" != *$'\n'* ]]
}
