#!/usr/bin/env bats
# resume_skip_gates.bats — `mother resume --skip-gates`.
#
# The owner (at a terminal) can resume an awaiting job so that the resumed run does NOT run the
# quality gates once. Contract asserted from the outside (job JSON, events, exit status, messages):
#   - owner-only: refused from an agent session and from a non-TTY stdin; a refusal changes nothing
#   - refused for an enforced-gates repo (message points at override_open) and combined with --option
#   - accepted: job goes ready with `skip_gates_once` set
#   - one-shot: the next run that would gate does not (gates_skipped {reason: operator}, no
#     gates_started, flag cleared); the run after that gates normally
#   - a job that would not have gated anyway (no crew gates, MOTHER_GATES_ENABLED=0) keeps the flag
#
# MOTHER_TEST_FORCE_TTY=1 stands in for the TTY (honoured only under MOTHER_TEST_ROOT=1).

bats_require_minimum_version 1.5.0
load 'test_helper'

setup() {
    setup_mother_env
    unset MOTHER_GATES_ENABLED MOTHER_PHI_REPOS MOTHER_JOB_ID CLAUDECODE CLAUDE_CODE_ENTRYPOINT \
          MOTHER_TEST_FORCE_TTY CLAUDE_SESSION_ID MOTHER_ORIGIN_SESSION
    export MOTHER_POSTURE_ENABLED=0
    export MOTHER_IDLE_REAP_SECONDS=120
    export MOTHER_RESULT_GRACE_SECONDS=120

    cat > "$_MOCK_BIN/gh" <<'GH'
#!/usr/bin/env bash
exit 0
GH
    chmod +x "$_MOCK_BIN/gh"
    # A worker that makes a new commit on its branch, pushes it and finishes cleanly (so every run
    # advances the branch, as a real resumed worker would).
    cat > "$_MOCK_BIN/claude" <<'CLAUDE'
#!/usr/bin/env bash
echo "$RANDOM$RANDOM $(date +%s)" >> run-marker.txt
git add run-marker.txt >/dev/null 2>&1
git -c user.email=t@example.com -c user.name=T commit -q -m "worker run" >/dev/null 2>&1 || true
git push -q -u origin HEAD >/dev/null 2>&1 || true
cat <<'EOF'
{"type":"assistant","message":{"id":"msg_sg","model":"claude-sonnet-5","parent_tool_use_id":null,"usage":{"input_tokens":10,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":5}}}
{"type":"result","subtype":"success","is_error":false,"total_cost_usd":0.01,"modelUsage":{}}
EOF
exit 0
CLAUDE
    chmod +x "$_MOCK_BIN/claude"

    ORIGIN="$MOTHER_ROOT/origin.git"
    REPO="$MOTHER_ROOT/work/gaterepo"
    mkdir -p "$REPO"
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
    ) >/dev/null 2>&1
}

teardown() { teardown_mother_env; }

# ---------------------------------------------------------------------------
# helpers

_sg_crew() {   # <mode> — a crew snapshot with one passing check
    jq -nc --arg mode "$1" '{
        version: 1, source_ref: "origin/main", source_sha: "abc", phi_sensitive: false,
        gates: {mode: $mode, max_attempts: 2, budget_minutes: 15,
                checks: [{name: "ok", run: "true", when: null, blocking: true, where: "any", timeout_s: 60, hint: null}]},
        lenses: null}'
}

# _sg_job <id> <crew-json|none> — an awaiting main-dir job on a seeded branch (one commit ahead of main).
_sg_job() {
    local id="$1" crew="${2:-none}" crew_jq="."
    [ "$crew" = "none" ] || crew_jq=".crew = $crew"
    (
        cd "$REPO"
        git checkout -q -B "feature/sg-$id" origin/main
        mkdir -p app; echo '<?php' > app/Foo.php
        git add app/Foo.php; git commit -q -m "feature work"
        git checkout -q main
    ) >/dev/null 2>&1
    make_job "$id" "awaiting" \
        '.isolation = "main-dir" | .repo = "gaterepo" | .repo_path = "'"$REPO"'"
         | .base_ref = "origin/main" | .branch = "feature/sg-'"$id"'"
         | .plan_path = "'"$MOTHER_ROOT/plans/$id.md"'" | .log_path = "'"$LOGS_DIR/$id.log"'"
         | .no_pr = true
         | .question = "which way?"
         | .suggested_config = {
               "cody":  {"model":"sonnet","effort":"medium","rationale":"t"},
               "redd":  {"model":"sonnet","effort":"medium","rationale":"t"},
               "marty": {"model":"sonnet","effort":"medium","rationale":"t"},
               "perri": {"model":"sonnet","effort":"medium","rationale":"t"}}
         | ('"$crew_jq"')'
    mkdir -p "$MOTHER_ROOT/plans"
    make_plan "$MOTHER_ROOT/plans/$id.md"
    touch "$LOGS_DIR/$id.log"
}

# _sg_owner_resume <id> [flags...] — resume as the owner at a (stand-in) terminal.
_sg_owner_resume() {
    local id="$1"; shift
    run env MOTHER_TEST_FORCE_TTY=1 mother resume "$id" "$@" "go on"
}

# _sg_await_again <id> — put a finished job back to awaiting, as a worker's own question would.
_sg_await_again() {
    local f="$JOBS_DIR/$1.json" tmp="$JOBS_DIR/$1.json.sgtmp"
    jq '.state = "awaiting" | .question = "again?" | .finished_at = null | .final_result_at = null' "$f" > "$tmp" && mv "$tmp" "$f"
}

_sg_field() { jq -r "$2" "$JOBS_DIR/$1.json"; }
_sg_events() { jq -s --arg k "$2" '[.[] | select(.kind == $k)] | length' "$EVENTS_DIR/$1.jsonl"; }
_sg_assert_untouched() {   # <id> — still awaiting, no flag, no answer recorded
    [ "$(_sg_field "$1" '.state')" = "awaiting" ]
    [ "$(_sg_field "$1" '.skip_gates_once // "none"')" = "none" ]
    [ "$(_sg_field "$1" '.pending_answer // "none"')" = "none" ]
}

# ---------------------------------------------------------------------------
# owner-only

@test "skip-gates is refused from an agent session and leaves the job untouched" {
    _sg_job sg-a1 "$(_sg_crew observe)"
    run env MOTHER_TEST_FORCE_TTY=1 CLAUDECODE=1 mother resume sg-a1 --skip-gates "go on"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--skip-gates is refused"* ]]
    _sg_assert_untouched sg-a1
}

@test "skip-gates is refused when stdin is not a terminal and leaves the job untouched" {
    _sg_job sg-a2 "$(_sg_crew observe)"
    run env -u MOTHER_TEST_FORCE_TTY mother resume sg-a2 --skip-gates "go on" < /dev/null
    [ "$status" -ne 0 ]
    [[ "$output" == *"--skip-gates is refused"* ]]
    _sg_assert_untouched sg-a2
}

@test "skip-gates is refused from a Mother worker and leaves the job untouched" {
    _sg_job sg-a3 "$(_sg_crew observe)"
    run env MOTHER_TEST_FORCE_TTY=1 MOTHER_JOB_ID=other mother resume sg-a3 --skip-gates "go on"
    [ "$status" -ne 0 ]
    _sg_assert_untouched sg-a3
}

@test "a plain resume from an agent session is still allowed (only --skip-gates is owner-only)" {
    _sg_job sg-a4 "$(_sg_crew observe)"
    run env CLAUDECODE=1 mother resume sg-a4 "go on"
    [ "$status" -eq 0 ]
    [ "$(_sg_field sg-a4 '.state')" = "ready" ]
    [ "$(_sg_field sg-a4 '.skip_gates_once // "none"')" = "none" ]
}

# ---------------------------------------------------------------------------
# refusals by job shape / flag combination

@test "skip-gates is refused for an enforced-gates repo and points at override_open" {
    _sg_job sg-b1 "$(_sg_crew enforce)"
    _sg_owner_resume sg-b1 --skip-gates
    [ "$status" -ne 0 ]
    [[ "$output" == *override_open* ]]
    _sg_assert_untouched sg-b1
}

@test "skip-gates combined with --option is refused and leaves the job untouched" {
    _sg_job sg-b2 "$(_sg_crew observe)"
    _sg_owner_resume sg-b2 --skip-gates --option resume_with_guidance
    [ "$status" -ne 0 ]
    _sg_assert_untouched sg-b2
}

# ---------------------------------------------------------------------------
# accepted

@test "the owner's skip-gates resume sends the job to ready with skip_gates_once set" {
    _sg_job sg-c1 "$(_sg_crew observe)"
    _sg_owner_resume sg-c1 --skip-gates
    [ "$status" -eq 0 ]
    [ "$(_sg_field sg-c1 '.state')" = "ready" ]
    [ "$(_sg_field sg-c1 '.skip_gates_once != null')" = "true" ]
    [ "$(_sg_field sg-c1 '.pending_answer')" = "go on" ]
}

@test "a resume without the flag does not set skip_gates_once" {
    _sg_job sg-c2 "$(_sg_crew observe)"
    _sg_owner_resume sg-c2
    [ "$status" -eq 0 ]
    [ "$(_sg_field sg-c2 '.skip_gates_once // "none"')" = "none" ]
}

# ---------------------------------------------------------------------------
# end to end: one-shot

@test "a resumed run with skip-gates does not gate; the following run gates as usual" {
    _sg_job sg-d1 "$(_sg_crew observe)"
    _sg_owner_resume sg-d1 --skip-gates
    [ "$status" -eq 0 ]

    run mother-run-job sg-d1
    [ "$status" -eq 0 ]
    [ "$(_sg_field sg-d1 '.state')" = "succeeded" ]
    [ "$(_sg_events sg-d1 gates_started)" = "0" ]
    [ "$(_sg_events sg-d1 gates_skipped)" = "1" ]
    jq -s -e '[.[] | select(.kind == "gates_skipped")][0].detail.reason == "operator"' "$EVENTS_DIR/sg-d1.jsonl" >/dev/null
    [ "$(_sg_field sg-d1 '.skip_gates_once // "none"')" = "none" ]
    [ "$(_sg_field sg-d1 'has("gates")')" = "false" ]

    # Next cycle, no flag: the gates run.
    _sg_await_again sg-d1
    _sg_owner_resume sg-d1
    [ "$status" -eq 0 ]
    run mother-run-job sg-d1
    [ "$status" -eq 0 ]
    [ "$(_sg_events sg-d1 gates_started)" = "1" ]
    [ "$(_sg_events sg-d1 gates_completed)" = "1" ]
    [ "$(_sg_events sg-d1 gates_skipped)" = "1" ]
    [ "$(_sg_field sg-d1 '.gates.status')" = "passed" ]
}

# ---------------------------------------------------------------------------
# the flag is only consumed by a run that would have gated

@test "a job with no crew gates keeps skip_gates_once: nothing was skipped, nothing is reported" {
    _sg_job sg-e1 none
    _sg_owner_resume sg-e1 --skip-gates
    [ "$status" -eq 0 ]
    run mother-run-job sg-e1
    [ "$status" -eq 0 ]
    [ "$(_sg_events sg-e1 gates_skipped)" = "0" ]
    [ "$(_sg_events sg-e1 gates_started)" = "0" ]
    [ "$(_sg_field sg-e1 '.skip_gates_once != null')" = "true" ]
}

@test "with MOTHER_GATES_ENABLED=0 the flag is not consumed" {
    _sg_job sg-e2 "$(_sg_crew observe)"
    _sg_owner_resume sg-e2 --skip-gates
    [ "$status" -eq 0 ]
    run env MOTHER_GATES_ENABLED=0 mother-run-job sg-e2
    [ "$status" -eq 0 ]
    [ "$(_sg_events sg-e2 gates_skipped)" = "0" ]
    [ "$(_sg_events sg-e2 gates_started)" = "0" ]
    [ "$(_sg_field sg-e2 '.skip_gates_once != null')" = "true" ]
}

# ---------------------------------------------------------------------------
# worker-path jobs and failed writes

@test "skip-gates is refused for a worker-path job (a worker could not clear the one-shot flag)" {
    _sg_job sg-f1 "$(_sg_crew observe)"
    local f="$JOBS_DIR/sg-f1.json"
    jq '.dispatch_via = "worker"' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    _sg_owner_resume sg-f1 --skip-gates
    [ "$status" -ne 0 ]
    [[ "$output" == *"not supported for worker-path jobs"* ]]
    _sg_assert_untouched sg-f1
    # A plain resume of the same job is fine.
    _sg_owner_resume sg-f1
    [ "$status" -eq 0 ]
}

@test "skip-gates is refused when the dispatch mode is worker, unless the job opts out with dispatch_via legacy" {
    _sg_job sg-f2 "$(_sg_crew observe)"
    run env MOTHER_TEST_FORCE_TTY=1 MOTHER_DISPATCH_MODE=worker mother resume sg-f2 --skip-gates "go on"
    [ "$status" -ne 0 ]
    [[ "$output" == *"worker-path"* ]]
    _sg_assert_untouched sg-f2
    local f="$JOBS_DIR/sg-f2.json"
    jq '.dispatch_via = "legacy"' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    run env MOTHER_TEST_FORCE_TTY=1 MOTHER_DISPATCH_MODE=worker mother resume sg-f2 --skip-gates "go on"
    [ "$status" -eq 0 ]
    [ "$(_sg_field sg-f2 '.skip_gates_once != null')" = "true" ]
}

@test "when the resume write fails the flag is not left behind (one atomic write)" {
    _sg_job sg-g1 "$(_sg_crew observe)"
    # Fail only the jq program that builds the resume document (it is the one that bumps resume_count).
    local real_jq; real_jq=$(command -v jq)
    cat > "$_MOCK_BIN/jq" <<JQ
#!/usr/bin/env bash
case "\$*" in *resume_count*) exit 5 ;; esac
exec "$real_jq" "\$@"
JQ
    chmod +x "$_MOCK_BIN/jq"
    _sg_owner_resume sg-g1 --skip-gates --max-cost 50
    rm -f "$_MOCK_BIN/jq"
    [ "$status" -ne 0 ]
    [[ "$output" == *"resume: jq update failed"* ]]
    [ "$(_sg_field sg-g1 '.state')" = "awaiting" ]
    [ "$(_sg_field sg-g1 '.skip_gates_once // "none"')" = "none" ]
}

# ---------------------------------------------------------------------------
# a leftover flag and the worker path

_sg_ready_again() {   # <id> — a finished job re-queued as ready, flag untouched
    local f="$JOBS_DIR/$1.json"
    jq '.state = "ready" | .finished_at = null | .final_result_at = null' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

@test "worker mode ignores a leftover skip_gates_once: gates run and the flag is untouched; a later non-worker run consumes it once" {
    _sg_job sg-w1 "$(_sg_crew observe)"
    # The flag as a resume --skip-gates leaves it (set directly: the owner guard is tested above).
    local f="$JOBS_DIR/sg-w1.json"
    jq '.state = "ready" | .skip_gates_once = {"at":"2026-01-01T00:00:00Z"}' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    [ "$(_sg_field sg-w1 '.skip_gates_once != null')" = "true" ]

    mkdir -p "$MOTHER_ROOT/outbox"
    run env MOTHER_WORKER_MODE=1 MOTHER_WORKER_OUTBOX_DIR="$MOTHER_ROOT/outbox" mother-run-job sg-w1
    [ "$status" -eq 0 ]
    [ "$(_sg_events sg-w1 gates_skipped)" = "0" ]
    [ "$(_sg_events sg-w1 gates_started)" = "1" ]
    [ "$(_sg_field sg-w1 '.skip_gates_once != null')" = "true" ]

    # Back on the legacy path the flag is honoured exactly once.
    _sg_ready_again sg-w1
    run mother-run-job sg-w1
    [ "$status" -eq 0 ]
    [ "$(_sg_events sg-w1 gates_skipped)" = "1" ]
    [ "$(_sg_events sg-w1 gates_started)" = "1" ]
    [ "$(_sg_field sg-w1 '.skip_gates_once // "none"')" = "none" ]
    _sg_ready_again sg-w1
    run mother-run-job sg-w1
    [ "$(_sg_events sg-w1 gates_started)" = "2" ]
}
