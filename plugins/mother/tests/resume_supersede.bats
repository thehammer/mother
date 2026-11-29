#!/usr/bin/env bats
# resume_supersede.bats — a resume that lands while the previous supervisor is still winding down.
#
# Incident: a job went awaiting/cost_cap, the worker exited, and the operator ran `mother resume`
# (state -> ready, resume_count bumped, pending_answer set) while the ORIGINAL supervisor
# (bin/mother-run-job) was still alive running its post-run checks. That supervisor saw `ready`
# (it only refused `awaiting`), ran the quality gates, and later made a terminal `succeeded`
# transition from `ready`, losing the operator's pending_answer.
#
# Contract under test:
#   - A supervisor whose job's resume_count moved past the value it started with, with the job now
#     ready/queued, is "superseded by a resume" (`_run_superseded_by_resume`). It must not gate,
#     review or make any state transition: `_run_heading_for_success` and `_gates_still_ours` say
#     no, and it exits cleanly after recording its own run (usage outcome `paused`) and emitting
#     `supervisor_yielded {reason: "resumed", resume_count_at_start, resume_count_now,
#     supervisor_pid}`. The job stays `ready` with the operator's pending_answer intact.
#   - A job that merely paused (awaiting, no resume) is unaffected: it stays awaiting, no yield.
#   - Starting a run (`_transition running`, `_job_transition running`) and `mother resume` drop the
#     stale `.limiter.wait` marker ("why hasn't this started") from the job; `.limiter` may be
#     missing or null.
#   - `mother resume` says (on stdout) when the previous run's supervisor is still alive.
#
# The end-to-end tests are deterministic: the worker stand-in parks on a gate file the test opens
# only AFTER it has performed the resume, so the resume always lands between the worker's pause
# and the supervisor's post-run decision. No test depends on sleep timing.

bats_require_minimum_version 1.5.0
load 'test_helper'

RS_RUN_JOB="$_BIN_DIR/mother-run-job"

setup() {
    setup_mother_env
    unset MOTHER_GATES_ENABLED MOTHER_PHI_REPOS MOTHER_JOB_ID CLAUDECODE CLAUDE_CODE_ENTRYPOINT
    export MOTHER_POSTURE_ENABLED=0
    export MOTHER_IDLE_REAP_SECONDS=120
    export MOTHER_RESULT_GRACE_SECONDS=120
    RS_SUP_PID=""
    RS_FAKE_PIDS="$MOTHER_ROOT/fake-supervisor-pids"; : > "$RS_FAKE_PIDS"
}

teardown() {
    # Open the worker's gate so nothing is left parked, then reap only what this test started.
    touch "$MOTHER_ROOT/release" 2>/dev/null || true
    if [ -n "${RS_SUP_PID:-}" ]; then kill "$RS_SUP_PID" 2>/dev/null || true; fi
    local p
    while read -r p; do [ -n "$p" ] && kill "$p" 2>/dev/null || true; done < "$RS_FAKE_PIDS"
    teardown_mother_env
}

# ---------------------------------------------------------------------------
# Helpers

# _rs_wait <timeout_s> <cmd...> — true as soon as the command succeeds (polls every 0.1s).
_rs_wait() {
    local t="$1" i=0; shift
    while ! "$@" >/dev/null 2>&1; do
        i=$((i + 1)); [ "$i" -lt $((t * 10)) ] || return 1
        sleep 0.1
    done
}

_rs_field() { jq -r "$2" "$JOBS_DIR/$1.json"; }
_rs_event_count() { # <id> <kind>
    [ -f "$EVENTS_DIR/$1.jsonl" ] || { echo 0; return 0; }
    jq -s --arg k "$2" '[.[] | select(.kind == $k)] | length' "$EVENTS_DIR/$1.jsonl"
}
_rs_kinds() { [ -f "$EVENTS_DIR/$1.jsonl" ] && jq -r '.kind' "$EVENTS_DIR/$1.jsonl" | tr '\n' ' '; }

# Load mother-run-job's pre-guard functions and set the globals the helpers read.
# Usage: _rs_load_run_job <id>
_rs_load_run_job() {
    SOURCE_ONLY=1 source "$RS_RUN_JOB" 2>/dev/null || true
    id="$1"
    job_file="$JOBS_DIR/$id.json"
    worker_pid=4242
    exit_code=0
    cancel_requested=0
    reaped_reason=""
    final_result_epoch=0
}

# The incident's job file: ready again after `mother resume`, with the resume bookkeeping, a PR, and a
# non-empty gate list, owned by the supervisor's worker pid.
# Usage: _rs_incident_job <id> [extra-jq]
_rs_incident_job() {
    local id="$1" extra="${2:-.}"
    make_job "$id" "ready" '
        .activity = null
        | .resume_count = 1
        | .resumed_at = "2026-11-28T21:47:30Z"
        | .pending_answer = "operator: raise the cap and carry on"
        | .pr_url = "https://github.com/acme/repo/pull/7"
        | .worker_pid = 4242
        | .crew = {version: 1, gates: {mode: "observe", max_attempts: 4, budget_minutes: 15,
            checks: [{name: "ok", run: "true", when: null, blocking: true, where: "any", timeout_s: 60, hint: null}]}}
        | ('"$extra"')'
}

# ---------------------------------------------------------------------------
# a. Unit: the supervisor's own view of "a resume superseded this run"

@test "a supervisor that started at resume_count 0 does not head for success once the job is ready with resume_count 1" {
    _rs_incident_job rs-u1
    _rs_load_run_job rs-u1
    run_resume_count_at_start=0

    run _run_heading_for_success
    [ "$status" -eq 1 ]
}

@test "the same job with the resume_count unchanged since the run started still heads for success" {
    _rs_incident_job rs-u2 '.state = "running"'
    _rs_load_run_job rs-u2
    run_resume_count_at_start=1

    run _run_heading_for_success
    [ "$status" -eq 0 ]
}

@test "_run_superseded_by_resume: count moved and job ready is superseded" {
    _rs_incident_job rs-t1
    _rs_load_run_job rs-t1
    run_resume_count_at_start=0
    run _run_superseded_by_resume
    [ "$status" -eq 0 ]
}

@test "_run_superseded_by_resume: count moved and job queued is superseded" {
    _rs_incident_job rs-t2 '.state = "queued"'
    _rs_load_run_job rs-t2
    run_resume_count_at_start=0
    run _run_superseded_by_resume
    [ "$status" -eq 0 ]
}

@test "_run_superseded_by_resume: count moved but job running is not superseded" {
    _rs_incident_job rs-t3 '.state = "running"'
    _rs_load_run_job rs-t3
    run_resume_count_at_start=0
    run _run_superseded_by_resume
    [ "$status" -eq 1 ]
}

@test "_run_superseded_by_resume: count moved but job awaiting is not superseded" {
    _rs_incident_job rs-t3b '.state = "awaiting"'
    _rs_load_run_job rs-t3b
    run_resume_count_at_start=0
    run _run_superseded_by_resume
    [ "$status" -eq 1 ]
}

@test "_run_superseded_by_resume: count unchanged and job ready is not superseded" {
    _rs_incident_job rs-t4
    _rs_load_run_job rs-t4
    run_resume_count_at_start=1
    run _run_superseded_by_resume
    [ "$status" -eq 1 ]
}

@test "_run_superseded_by_resume: a job with no resume_count counts as 0 on both sides" {
    make_job rs-t5 "ready"
    _rs_load_run_job rs-t5
    run_resume_count_at_start=0
    run _run_superseded_by_resume
    [ "$status" -eq 1 ]

    # ...and a first resume (null -> 1) against a run that started with no count is a supersede.
    make_job rs-t6 "ready" '.resume_count = 1'
    _rs_load_run_job rs-t6
    run_resume_count_at_start=0
    run _run_superseded_by_resume
    [ "$status" -eq 0 ]
}

@test "_gates_still_ours is false once a resume superseded the run, even though this supervisor owns the worker" {
    _rs_incident_job rs-u3
    _rs_load_run_job rs-u3
    run_resume_count_at_start=0

    run _gates_still_ours
    [ "$status" -eq 1 ]
}

@test "_gates_still_ours is true while the run is still ours (resume_count unchanged)" {
    _rs_incident_job rs-u4 '.state = "running"'
    _rs_load_run_job rs-u4
    run_resume_count_at_start=1

    run _gates_still_ours
    [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# b. End to end: a real supervisor, a worker that pauses with a cost-cap await, a resume that lands
#    while the worker is still parked (so before the supervisor's post-run decision).

_rs_e2e_repo() {
    ORIGIN="$MOTHER_ROOT/origin.git"
    REPO="$MOTHER_ROOT/work/rsrepo"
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
    cat > "$_MOCK_BIN/gh" <<'GH'
#!/usr/bin/env bash
exit 0
GH
    chmod +x "$_MOCK_BIN/gh"
}

# _rs_e2e_job <id> — a ready main-dir job on a seeded branch (one commit ahead of origin/main), with one
# passing observe-mode gate in its crew snapshot.
_rs_e2e_job() {
    local id="$1" branch="feature/rs-$1"
    (
        cd "$REPO"
        git checkout -q -B "$branch" origin/main
        mkdir -p app
        echo '<?php' > app/Foo.php
        git add app/Foo.php
        git commit -q -m "feature work for $branch"
        git checkout -q main
    ) >/dev/null 2>&1
    make_job "$id" "ready" '
        .isolation = "main-dir"
        | .repo = "rsrepo"
        | .repo_path = "'"$REPO"'"
        | .base_ref = "origin/main"
        | .branch = "'"$branch"'"
        | .plan_path = "'"$MOTHER_ROOT/plans/$id.md"'"
        | .log_path = "'"$LOGS_DIR/$id.log"'"
        | .suggested_config = {
              "cody":  {"model":"sonnet","effort":"medium","rationale":"test"},
              "redd":  {"model":"sonnet","effort":"medium","rationale":"test"},
              "marty": {"model":"sonnet","effort":"medium","rationale":"test"},
              "perri": {"model":"sonnet","effort":"medium","rationale":"test"}
          }
        | .crew = {version: 1, source_ref: "origin/main", source_sha: "abc", phi_sensitive: false,
            gates: {mode: "observe", max_attempts: 4, budget_minutes: 15,
                    checks: [{name: "ok", run: "true", when: null, blocking: true, where: "any", timeout_s: 60, hint: null}]},
            lenses: null}'
    mkdir -p "$MOTHER_ROOT/plans"
    make_plan "$MOTHER_ROOT/plans/$id.md"
    touch "$LOGS_DIR/$id.log"
}

# _rs_e2e_worker <id> <mode> — configure the claude stand-in.
#   cost_cap_held   push, hit the cost cap (flag file), `mother await`, then park on $MOTHER_ROOT/release
#                   (the test opens it after the resume), then end the session cleanly.
#   cost_cap_exit   the same, but end right after the await (nobody resumes).
# Step markers land in $MOCK_CLAUDE_STEP_LOG; step 3 (`await`) done means "paused".
_rs_e2e_worker() {
    local id="$1" mode="$2"
    export MOCK_CLAUDE_STEP_LOG="$MOTHER_ROOT/steps"
    export MOTHER_CLAUDE_PROJECTS_DIR="$MOTHER_ROOT/claude-projects"
    mkdir -p "$MOCK_CLAUDE_STEP_LOG" "$MOTHER_CLAUDE_PROJECTS_DIR"
    {
        echo "push"
        echo "write $RUNNER_DIR/$id.cost-cap Spent \$0.02 of the \$0.01 cap"
        echo "await The cost cap was reached; how should I proceed?"
        [ "$mode" = "cost_cap_held" ] && echo "wait-file $MOTHER_ROOT/release 120"
    } > "$MOTHER_ROOT/worker-script"
    export MOCK_CLAUDE_SCRIPT="$MOTHER_ROOT/worker-script"
}

_rs_start_supervisor() { # <id>
    mother-run-job "$1" >"$MOTHER_ROOT/supervisor.out" 2>&1 3>&- &
    RS_SUP_PID=$!
}

_rs_supervisor_gone() { ! kill -0 "$RS_SUP_PID" 2>/dev/null; }
_rs_paused_by_worker() { [ -f "$MOCK_CLAUDE_STEP_LOG/inv1.step3" ] && [ "$(_rs_field "$1" '.state')" = "awaiting" ]; }

# _rs_runs_rows <id> <outcome> — count of runs.jsonl rows for the job with that outcome.
_rs_runs_rows() {
    [ -f "$MOTHER_ROOT/metrics/runs.jsonl" ] || { echo 0; return 0; }
    jq -s --arg id "$1" --arg o "$2" '[.[] | select(.job_id == $id and .outcome == $o)] | length' \
        "$MOTHER_ROOT/metrics/runs.jsonl"
}

@test "a resume that lands while the old supervisor winds down leaves the job ready for the resumed run: no gates, no succeeded, operator's answer kept" {
    local id="rs-e2e-1"
    _rs_e2e_repo
    _rs_e2e_job "$id"
    _rs_e2e_worker "$id" cost_cap_held

    _rs_start_supervisor "$id"

    # The worker has paused the job (cost cap) and is parked on the release gate.
    _rs_wait 60 _rs_paused_by_worker "$id"
    [ "$(_rs_field "$id" '.state')" = "awaiting" ]
    [ "$(_rs_field "$id" '.paused_reason')" = "cost_cap" ]
    # ...and the supervisor is alive and has not finished the run.
    kill -0 "$RS_SUP_PID"

    # The operator answers. The supervisor is still alive, the worker has not exited yet.
    run mother resume "$id" --max-cost 5 "raise the cap and carry on"
    [ "$status" -eq 0 ]
    [ "$(_rs_field "$id" '.state')" = "ready" ]
    [ "$(_rs_field "$id" '.resume_count')" = "1" ]
    [ "$(_rs_field "$id" '.pending_answer')" = "raise the cap and carry on" ]

    # Only now does the worker end its session, so the supervisor's post-run decision sees `ready`.
    touch "$MOTHER_ROOT/release"
    _rs_wait 60 _rs_supervisor_gone

    # The old supervisor stepped aside: nothing gated, nothing terminal, the answer is still queued.
    [ "$(_rs_field "$id" '.state')" = "ready" ]
    [ "$(_rs_field "$id" '.pending_answer')" = "raise the cap and carry on" ]
    [ "$(_rs_field "$id" '.finished_at')" = "null" ]
    [ "$(_rs_event_count "$id" gates_started)" -eq 0 ]
    [ "$(_rs_event_count "$id" gates_completed)" -eq 0 ]
    [ "$(_rs_event_count "$id" succeeded)" -eq 0 ]
    [ "$(_rs_event_count "$id" failed)" -eq 0 ]
    [ "$(_rs_field "$id" 'has("gates")')" = "false" ]

    # It says why it stepped aside.
    [ "$(_rs_event_count "$id" supervisor_yielded)" -eq 1 ]
    jq -s -e --argjson pid "$RS_SUP_PID" '
        [.[] | select(.kind == "supervisor_yielded") | .detail][0]
        | .reason == "resumed" and .resume_count_at_start == 0 and .resume_count_now == 1
          and .supervisor_pid == $pid' "$EVENTS_DIR/$id.jsonl" >/dev/null

    # Its run is still accounted for, as a paused run.
    [ "$(_rs_runs_rows "$id" paused)" -ge 1 ]
    [ "$(_rs_runs_rows "$id" succeeded)" -eq 0 ]
}

@test "HR-2 second half: after the old supervisor yields, the resumed run spawns, consumes the operator's answer and gates exactly once" {
    local id="rs-e2e-3"
    _rs_e2e_repo
    _rs_e2e_job "$id"
    # No PR in this fixture: a branch with commits is the deliverable.
    local jf="$JOBS_DIR/$id.json"; jq '.no_pr = true' "$jf" > "$jf.tmp" && mv "$jf.tmp" "$jf"
    _rs_e2e_worker "$id" cost_cap_held
    # Invocation 2 (the resumed run) just pushes and ends; its prompt is recorded.
    printf 'push\n' > "$MOTHER_ROOT/worker-script-2"
    export MOCK_CLAUDE_SCRIPT_2="$MOTHER_ROOT/worker-script-2"

    _rs_start_supervisor "$id"
    _rs_wait 60 _rs_paused_by_worker "$id"
    run mother resume "$id" --max-cost 5 "raise the cap and carry on"
    [ "$status" -eq 0 ]
    touch "$MOTHER_ROOT/release"
    _rs_wait 60 _rs_supervisor_gone
    [ "$(_rs_event_count "$id" supervisor_yielded)" -eq 1 ]
    [ "$(_rs_event_count "$id" gates_started)" -eq 0 ]
    [ "$(_rs_field "$id" '.state')" = "ready" ]

    # The resumed run (what dispatch starts once the old supervisor is gone).
    export MOCK_CLAUDE_STDIN_FILE="$MOTHER_ROOT/prompt-2"
    run mother-run-job "$id"
    [ "$status" -eq 0 ]

    # It was handed the operator's answer, and the answer is consumed.
    grep -q "raise the cap and carry on" "$MOTHER_ROOT/prompt-2"
    [ "$(_rs_field "$id" '.pending_answer // "none"')" = "none" ]
    # The gates ran once, for this run, and the job finished.
    [ "$(_rs_event_count "$id" gates_started)" -eq 1 ]
    [ "$(_rs_event_count "$id" gates_completed)" -eq 1 ]
    [ "$(_rs_field "$id" '.state')" = "succeeded" ] || { echo "state=$(_rs_field "$id" '.state') reason=$(_rs_field "$id" '.failure_reason')"; return 1; }
    [ "$(_rs_event_count "$id" supervisor_yielded)" -eq 1 ]
}

@test "a job that paused and was NOT resumed stays awaiting: paused usage row, no yield, no gates" {
    local id="rs-e2e-2"
    _rs_e2e_repo
    _rs_e2e_job "$id"
    _rs_e2e_worker "$id" cost_cap_exit

    _rs_start_supervisor "$id"
    _rs_wait 60 _rs_supervisor_gone

    [ "$(_rs_field "$id" '.state')" = "awaiting" ]
    [ "$(_rs_field "$id" '.paused_reason')" = "cost_cap" ]
    [ "$(_rs_event_count "$id" supervisor_yielded)" -eq 0 ]
    [ "$(_rs_event_count "$id" gates_started)" -eq 0 ]
    [ "$(_rs_event_count "$id" succeeded)" -eq 0 ]
    [ "$(_rs_runs_rows "$id" paused)" -ge 1 ]
}

# ---------------------------------------------------------------------------
# c. The "why hasn't this started" marker (.limiter.wait) is cleared when the job starts or is resumed

_rs_wait_marker='{code: "next", reason: "next in line", source: "dispatch", advisory: false, since: "2026-11-28T20:00:00Z"}'

@test "mother resume drops the stale .limiter.wait marker and keeps the rest of .limiter" {
    make_job rs-m1 "awaiting" '
        .paused_reason = "user" | .question = "q?"
        | .limiter = {wait: '"$_rs_wait_marker"', estimate: {usd_per_min: 0.5, source: "default"}}'

    run mother resume rs-m1 "go on"
    [ "$status" -eq 0 ]
    [ "$(_rs_field rs-m1 '.state')" = "ready" ]
    [ "$(_rs_field rs-m1 '.limiter | has("wait")')" = "false" ]
    [ "$(_rs_field rs-m1 '.limiter.estimate.usd_per_min')" = "0.5" ]
}

@test "mother resume works on a job whose .limiter is null" {
    make_job rs-m2 "awaiting" '.paused_reason = "user" | .question = "q?" | .limiter = null'
    run mother resume rs-m2 "go on"
    [ "$status" -eq 0 ]
    [ "$(_rs_field rs-m2 '.state')" = "ready" ]
    [ "$(_rs_field rs-m2 '.pending_answer')" = "go on" ]
}

@test "mother resume works on a job with no .limiter key and does not invent one" {
    make_job rs-m3 "awaiting" '.paused_reason = "user" | .question = "q?"'
    run mother resume rs-m3 "go on"
    [ "$status" -eq 0 ]
    [ "$(_rs_field rs-m3 '.state')" = "ready" ]
    [ "$(_rs_field rs-m3 'has("limiter")')" = "false" ]
}

@test "_job_transition running (lib/state.sh) drops .limiter.wait and keeps the rest of .limiter" {
    source "$MOTHER_LIB_DIR/state.sh"
    make_job rs-m4 "ready" '.limiter = {wait: '"$_rs_wait_marker"', estimate: {usd_per_min: 0.5}}'

    run _job_transition rs-m4 running '{}'
    [ "$status" -eq 0 ]
    [ "$(_rs_field rs-m4 '.state')" = "running" ]
    [ "$(_rs_field rs-m4 '.limiter | has("wait")')" = "false" ]
    [ "$(_rs_field rs-m4 '.limiter.estimate.usd_per_min')" = "0.5" ]
}

@test "_job_transition running tolerates a null or missing .limiter" {
    source "$MOTHER_LIB_DIR/state.sh"
    make_job rs-m5 "ready" '.limiter = null'
    make_job rs-m6 "ready"

    run _job_transition rs-m5 running '{}'
    [ "$status" -eq 0 ]
    [ "$(_rs_field rs-m5 '.state')" = "running" ]

    run _job_transition rs-m6 running '{}'
    [ "$status" -eq 0 ]
    [ "$(_rs_field rs-m6 '.state')" = "running" ]
    [ "$(_rs_field rs-m6 'has("limiter")')" = "false" ]
}

@test "the supervisor's _transition running drops .limiter.wait and keeps the rest of .limiter" {
    make_job rs-m7 "ready" '.limiter = {wait: '"$_rs_wait_marker"', estimate: {usd_per_min: 0.5}}'
    _rs_load_run_job rs-m7

    run _transition running '{}'
    [ "$status" -eq 0 ]
    [ "$(_rs_field rs-m7 '.state')" = "running" ]
    [ "$(_rs_field rs-m7 '.limiter | has("wait")')" = "false" ]
    [ "$(_rs_field rs-m7 '.limiter.estimate.usd_per_min')" = "0.5" ]
}

@test "the supervisor's _transition running tolerates a null or missing .limiter" {
    make_job rs-m8 "ready" '.limiter = null'
    make_job rs-m9 "ready"

    _rs_load_run_job rs-m8
    run _transition running '{}'
    [ "$status" -eq 0 ]
    [ "$(_rs_field rs-m8 '.state')" = "running" ]

    _rs_load_run_job rs-m9
    run _transition running '{}'
    [ "$status" -eq 0 ]
    [ "$(_rs_field rs-m9 '.state')" = "running" ]
    [ "$(_rs_field rs-m9 'has("limiter")')" = "false" ]
}

# ---------------------------------------------------------------------------
# d. `mother resume` tells the operator when the previous run's supervisor is still alive

# A live supervisor stand-in: a process whose command line is a `mother-run-job`, registered in
# runner/children/<pid>.json like the runner does. Sets RS_SPID.
_rs_fake_supervisor() {
    local jid="$1"
    mkdir -p "$MOTHER_ROOT/sup"
    printf '#!/usr/bin/env bash\nwhile :; do sleep 0.2; done\n' > "$MOTHER_ROOT/sup/mother-run-job"
    chmod +x "$MOTHER_ROOT/sup/mother-run-job"
    "$MOTHER_ROOT/sup/mother-run-job" >/dev/null 2>&1 3>&- &
    RS_SPID=$!
    echo "$RS_SPID" >> "$RS_FAKE_PIDS"
    _rs_wait 5 _rs_is_supervisor "$RS_SPID"
    mkdir -p "$RUNNER_DIR/children"
    jq -nc --argjson p "$RS_SPID" --arg j "$jid" '{pid: $p, job_id: $j, started_at: "2026-11-28T21:00:00Z"}' \
        > "$RUNNER_DIR/children/$RS_SPID.json"
}
_rs_is_supervisor() { [[ "$(ps -o command= -p "$1" 2>/dev/null)" == *mother-run-job* ]]; }

@test "mother resume notes on stdout that the previous run's supervisor is still winding down" {
    make_job rs-n1 "awaiting" '.paused_reason = "user" | .question = "q?"'
    _rs_fake_supervisor rs-n1

    run --separate-stderr mother resume rs-n1 "go on"
    [ "$status" -eq 0 ]
    [ "$(_rs_field rs-n1 '.state')" = "ready" ]
    [[ "$output" == *"still winding down (supervisor pid $RS_SPID)"* ]]
    [[ "$output" == *"rs-n1"* ]]
}

@test "mother resume prints no winding-down note when no supervisor is alive for the job" {
    make_job rs-n2 "awaiting" '.paused_reason = "user" | .question = "q?"'

    run --separate-stderr mother resume rs-n2 "go on"
    [ "$status" -eq 0 ]
    [ "$(_rs_field rs-n2 '.state')" = "ready" ]
    [[ "$output" != *"winding down"* ]]
}

@test "mother resume prints no note for a supervisor entry whose pid is dead, nor for another job's supervisor" {
    make_job rs-n3 "awaiting" '.paused_reason = "user" | .question = "q?"'
    mkdir -p "$RUNNER_DIR/children"
    # A finished process: its pid is dead by the time resume looks.
    ( exit 0 ) & local dead=$!
    wait "$dead" 2>/dev/null || true
    jq -nc --argjson p "$dead" '{pid: $p, job_id: "rs-n3", started_at: "2026-11-28T21:00:00Z"}' \
        > "$RUNNER_DIR/children/$dead.json"
    # A live supervisor, but for a different job.
    _rs_fake_supervisor some-other-job

    run --separate-stderr mother resume rs-n3 "go on"
    [ "$status" -eq 0 ]
    [[ "$output" != *"winding down"* ]]
}
