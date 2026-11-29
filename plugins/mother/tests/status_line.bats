#!/usr/bin/env bats
# status_line.bats — the one plain line saying what a job is doing right now (lib/status_line.sh and
# its renderers: `mother list`, `mother status <id>`, the JSON surfaces, runner/status-lines.json).
#
# Origin: 2026-11-28 incident. A job resumed while its OLD supervisor was still gating sat `ready`
# for 40 minutes, and the only thing Mother said about it was `[WAIT next]` / "Waiting: next to start".
# The line must come from LIVE facts (a supervisor is alive, a gate is in progress, dispatch is drained),
# never only from the last-written `limiter.wait` marker.
#
# Contract under test:
#   mother_job_status_json <job> [<limiter block>]  {phase, reason, text, since, supervisor_pid, gate, outlived_s}
#   reason is a closed enum: gates_running gate_fix review_wave worker limiter cost_cap quota_gate gate_hold
#     review_hold operator_hold adherence_blocked question supervisor_wait dependency_wait backoff drained
#     ratelimit_paused low_disk next done
#   text forms   held: <reason> since HH:MM UTC | running: <what>, <duration> | waiting: next to start
#   ready/queued precedence: live supervisor, queued -> dependency_wait, future not_before -> backoff,
#     drain flag, then limiter.wait.code
#   A supervisor alive longer than MOTHER_SUPERVISOR_OUTLIVE_WARN_S past a non-running job's state is flagged.
#   `mother list` has a trailing STATUS column; `mother status <id>` prints `Status:` (no `Waiting:`).
#   mother-runner --status-lines-tick publishes runner/status-lines.json.

load 'test_helper'

setup() {
    setup_mother_env
    export HOME="$MOTHER_ROOT/home"; mkdir -p "$HOME"
    export MOTHER_NOTIFY_TRANSPORT=none MOTHER_POSTURE_ENABLED=0
    unset MOTHER_JOB_ID MOTHER_STATUS_LINES_INTERVAL
    # Fixtures use fixed 2026-11-28 timestamps; the outlive flag must not fire unless a test asks for it.
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=100000000

    # A live supervisor stand-in whose command line really contains `mother-run-job`.
    _SUP_DIR="$MOTHER_ROOT/sup"; mkdir -p "$_SUP_DIR"
    printf '#!/usr/bin/env bash\nwhile :; do sleep 0.2; done\n' > "$_SUP_DIR/mother-run-job"
    chmod +x "$_SUP_DIR/mother-run-job"
    REAL_PS=$(PATH=/bin:/usr/bin command -v ps)
    SLEEPPIDS="$MOTHER_ROOT/sleeppids"; : > "$SLEEPPIDS"
}

teardown() {
    # Kill only the stand-ins this test started, by exact pid.
    local p
    while read -r p; do [ -n "$p" ] && kill "$p" 2>/dev/null || true; done < "$SLEEPPIDS"
    teardown_mother_env
}

# ---- helpers ----

_wait_until() {
    local t="$1" i=0; shift
    while ! "$@" >/dev/null 2>&1; do
        i=$((i + 1)); [ "$i" -lt $((t * 10)) ] || return 1
        sleep 0.1
    done
}
_is_supervisor() { [[ "$("$REAL_PS" -o command= -p "$1" 2>/dev/null)" == *mother-run-job* ]]; }

# Start a live supervisor stand-in and register it in runner/children for <job>. Sets SPID.
_fake_supervisor() {
    local jid="$1"
    "$_SUP_DIR/mother-run-job" >/dev/null 2>&1 3>&- &
    SPID=$!
    echo "$SPID" >> "$SLEEPPIDS"
    _wait_until 5 _is_supervisor "$SPID"
    mkdir -p "$RUNNER_DIR/children"
    jq -nc --argjson p "$SPID" --arg j "$jid" '{pid:$p, job_id:$j, started_at:"2026-09-01T00:00:00Z"}' \
        > "$RUNNER_DIR/children/$SPID.json"
}

# ISO-8601 UTC <seconds> in the past.
_ago() { /usr/bin/perl -MPOSIX=strftime -e 'print strftime("%Y-%m-%dT%H:%M:%SZ", gmtime(time - $ARGV[0]))' "$1"; }

# The status object for a job, from a direct call to the library.
_sj() {   # <job id> [<limiter block json>]
    local id="$1"; shift
    bash -c "set -u; source '$_LIB_DIR/state.sh'; source '$_LIB_DIR/status_line.sh'; mother_job_status_json \"\$@\"" _ "$JOBS_DIR/$id.json" "$@"
}
_text()   { _sj "$@" | jq -r '.text'; }
_reason() { _sj "$@" | jq -r '.reason'; }
_phase()  { _sj "$@" | jq -r '.phase'; }

_m() { mother "$@" < /dev/null; }

# ===========================================================================
# The 2026-11-28 incident
# ===========================================================================

# A job that was resumed while its previous supervisor was still running the repo's gates. Its job file
# still says state ready / activity gating, and the limiter's marker (written once, never refreshed
# while the code stays `next`) says "next to start".
_incident() {
    INC=inc-1
    _fake_supervisor "$INC"
    make_job "$INC" ready "
        .activity = \"gating\"
        | .limiter = {wait: {code: \"next\", reason: \"next to start\", source: \"dispatch\", advisory: false, since: \"2026-11-28T21:47:49Z\"}}
        | .gates_live = {attempt: 1, max_attempts: 3, started_at: \"$(_ago 300)\"}
        | .resumed_at = \"2026-11-28T21:47:30Z\"
        | .started_at = \"$(_ago 1800)\""
    mkdir -p "$MOTHER_ROOT/crew/$INC/gates/1"
    jq -nc --arg s "$(_ago 300)" '{name: "swift-ci", index: 1, total: 1, started_at: $s}' \
        > "$MOTHER_ROOT/crew/$INC/gates/1/current.json"
}

@test "incident: mother list says the previous run is gating and never [WAIT next]" {
    _incident
    run _m list
    [ "$status" -eq 0 ]
    local row; row=$(grep "^$INC " <<<"$output")
    [[ "$row" != *"[WAIT next]"* ]]
    [[ "$row" != *"WAIT"* ]]
    [[ "$row" == *"running: gates of the previous run (supervisor pid $SPID)"* ]]
    [[ "$row" == *"swift-ci"* ]]
    [[ "$row" == *"[gating]"* ]]
    [[ "$row" != *"waiting: next to start"* ]]
}

@test "incident: mother list has a trailing STATUS column after TITLE" {
    _incident
    run _m list
    local head; head=$(head -1 <<<"$output")
    [[ "$head" == *"TITLE"*"STATUS" ]]
    # the status text follows the title on the row
    [[ "$(grep "^$INC " <<<"$output")" == *"test job"*"running: gates of the previous run"* ]]
}

@test "incident: mother status <id> prints the same line and not Waiting: next to start" {
    _incident
    run _m status "$INC"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Status: running: gates of the previous run (supervisor pid $SPID)"* ]]
    [[ "$output" == *"swift-ci"* ]]
    [[ "$output" != *"Waiting: next to start"* ]]
    [[ "$output" != *"Waiting:"* ]]
}

@test "incident: list --format json and status --format json carry status_facts.reason gates_running and a matching status_line" {
    _incident
    run _m list --format json
    [ "$status" -eq 0 ]
    local rec; rec=$(jq -c --arg id "$INC" '(if type == "array" then . else .jobs end)[] | select(.id == $id)' <<<"$output")
    [ "$(jq -r '.status_facts.reason' <<<"$rec")" = "gates_running" ]
    [ "$(jq -r '.status_facts.phase' <<<"$rec")" = "running" ]
    [ "$(jq -r '.status_facts.supervisor_pid' <<<"$rec")" = "$SPID" ]
    [ "$(jq -r '.status_facts.gate.name' <<<"$rec")" = "swift-ci" ]
    [ "$(jq -r '.status_line' <<<"$rec")" = "$(jq -r '.status_facts.text' <<<"$rec")" ]
    [[ "$(jq -r '.status_line' <<<"$rec")" == "running: gates of the previous run (supervisor pid $SPID)"* ]]

    run _m status "$INC" --format json
    [ "$status" -eq 0 ]
    [ "$(jq -r '.job.status_facts.reason' <<<"$output")" = "gates_running" ]
    [ "$(jq -r '.job.status_line' <<<"$output")" = "$(jq -r '.job.status_facts.text' <<<"$output")" ]
    [[ "$(jq -r '.job.status_line' <<<"$output")" == "running: gates of the previous run (supervisor pid $SPID)"* ]]
}

@test "incident: the line comes from live facts, so a stale limiter.wait of next does not win over a live supervisor" {
    # no gating this time: the old supervisor is alive for some other reason
    _fake_supervisor stale-1
    make_job stale-1 ready '.resumed_at = "2026-11-28T21:47:30Z" | .limiter = {wait: {code: "next", reason: "next to start", source: "dispatch", advisory: false, since: "2026-11-28T21:47:49Z"}}'
    run _text stale-1
    [[ "$output" != *"next to start"* ]]
    [ "$(_reason stale-1)" = "supervisor_wait" ]
}

@test "precedence: a live supervisor beats every other ready/queued explanation" {
    _fake_supervisor prec-1
    make_job prec-1 ready ".not_before = $(( $(date +%s) + 600 )) | .limiter = {wait: {code: \"quota_over_cap\", reason: \"quota gate: 5h at 93% ≥ cap 90%\", source: \"dispatch\", advisory: false}}"
    _write_drain
    [ "$(_reason prec-1)" = "supervisor_wait" ]
    _fake_supervisor prec-2
    make_job prec-2 queued '.dep_wait = {dep_id: "x", status: "wait", reason: "dependency x is open"}'
    [ "$(_reason prec-2)" = "supervisor_wait" ]
}

# ===========================================================================
# One test per reason in the closed enum
# ===========================================================================

_write_drain() { jq -nc --arg s "${1:-2026-11-28T20:00:00Z}" --arg r "${2:-upgrade}" '{since:$s, by:"t@h", reason:$r}' > "$RUNNER_DIR/drain.json"; }

@test "reason gates_running: a running job in its gates names the gate, the attempt and how long" {
    make_job g-1 running ".activity = \"gating\" | .started_at = \"$(_ago 3000)\" | .gates_live = {attempt: 2, max_attempts: 3, started_at: \"$(_ago 600)\"}"
    mkdir -p "$MOTHER_ROOT/crew/g-1/gates/2"
    jq -nc --arg s "$(_ago 600)" '{name: "lint", index: 2, total: 4, started_at: $s}' > "$MOTHER_ROOT/crew/g-1/gates/2/current.json"
    [ "$(_reason g-1)" = "gates_running" ]
    [ "$(_phase g-1)" = "running" ]
    [[ "$(_text g-1)" == "running: gate lint (2/4), attempt 2/3, 10 min" ]]
    [ "$(_sj g-1 | jq -r '.gate.name + "," + (.gate.index|tostring) + "," + (.gate.total|tostring) + "," + (.gate.attempt|tostring) + "," + (.gate.max_attempts|tostring)')" = "lint,2,4,2,3" ]
}

@test "reason gates_running: with no current-gate file it still says gates are running" {
    make_job g-2 running ".activity = \"gating\" | .started_at = \"$(_ago 300)\" | .gates_live = {attempt: 1, max_attempts: 3, started_at: \"$(_ago 300)\"}"
    [ "$(_reason g-2)" = "gates_running" ]
    [[ "$(_text g-2)" == "running: gates, attempt 1/3, "* ]]
}

@test "reason gate_fix: the worker fixing red gates says which attempt" {
    make_job gf-1 running ".activity = \"gate_fix\" | .started_at = \"$(_ago 3000)\" | .gates = {attempt: 2, max_attempts: 3, finished_at: \"$(_ago 240)\"}"
    [ "$(_reason gf-1)" = "gate_fix" ]
    [ "$(_phase gf-1)" = "running" ]
    [[ "$(_text gf-1)" == "running: fixing red gates, attempt 2/3, 4 min" ]]
}

@test "reason review_wave: the wave and the rework phase are both named, with the cycle" {
    make_job rw-1 running ".activity = \"review_wave\" | .started_at = \"$(_ago 3000)\" | .review_wave = {cycle: 1, cycle_cap: 2}"
    [ "$(_reason rw-1)" = "review_wave" ]
    [[ "$(_text rw-1)" == "running: review wave, cycle 1/2, "* ]]
    make_job rw-2 running ".activity = \"review_rework\" | .started_at = \"$(_ago 3000)\" | .review_wave = {cycle: 2, cycle_cap: 2}"
    [ "$(_reason rw-2)" = "review_wave" ]
    [[ "$(_text rw-2)" == "running: addressing review findings, cycle 2/2, "* ]]
}

@test "reason worker: a plainly running job says worker, its attempt kind and how long" {
    _fake_supervisor w-1
    make_job w-1 running ".started_at = \"$(_ago 7500)\""
    [ "$(_reason w-1)" = "worker" ]
    [ "$(_phase w-1)" = "running" ]
    [ "$(_text w-1)" = "running: worker (first attempt), 2 h 5 min" ]
    _fake_supervisor w-2
    make_job w-2 running ".activity = \"cody_rework\" | .started_at = \"$(_ago 120)\""
    [[ "$(_text w-2)" == "running: worker (cody_rework), 2 min" ]]
}

@test "reason limiter: a running job held at its boundary is held, one that is only about to be stays running" {
    make_job lh-1 running '.limiter_hold = {code: "backoff", reason: "provider rate limit", since: "2026-11-28T21:00:00Z", at_boundary: true}'
    [ "$(_reason lh-1)" = "limiter" ]
    [ "$(_phase lh-1)" = "held" ]
    [ "$(_text lh-1)" = "held: limiter hold (provider rate limit) since 21:00 UTC" ]
    make_job lh-2 running '.limiter_hold = {code: "backoff", reason: "provider rate limit", since: "2026-11-28T21:00:00Z", at_boundary: false}'
    [ "$(_reason lh-2)" = "limiter" ]
    [ "$(_phase lh-2)" = "running" ]
    [[ "$(_text lh-2)" == "running: worker, limiter hold at next boundary (provider rate limit)" ]]
}

@test "reason cost_cap: names the spend and the cap and how to continue" {
    make_job cc-1 awaiting '.paused_reason = "cost_cap" | .paused_at = "2026-11-28T21:47:49Z" | .max_cost_usd = 10 | .actual_cost_usd = 12.5'
    [ "$(_reason cc-1)" = "cost_cap" ]
    [ "$(_phase cc-1)" = "held" ]
    [ "$(_text cc-1)" = 'held: cost cap: $12.50 of $10; resume with --max-cost since 21:47 UTC' ]
}

@test "reason quota_gate: an awaiting job paused by the quota gate says it resumes by itself" {
    make_job qg-1 awaiting '.paused_reason = "quota_5h" | .paused_at = "2026-11-28T21:47:49Z"'
    [ "$(_reason qg-1)" = "quota_gate" ]
    [ "$(_text qg-1)" = "held: quota gate; resumes by itself since 21:47 UTC" ]
}

@test "reason limiter: an awaiting job parked by the limiter says it resumes by itself" {
    make_job lp-1 awaiting '.paused_reason = "limiter_hold" | .activity = "limiter_hold" | .paused_at = "2026-11-28T21:47:49Z"'
    [ "$(_reason lp-1)" = "limiter" ]
    [ "$(_text lp-1)" = "held: limiter hold; resumes by itself since 21:47 UTC" ]
}

@test "reason gate_hold: names the command that answers it" {
    make_job gh-1 awaiting '.paused_reason = "gate_hold" | .activity = "gate_hold" | .paused_at = "2026-11-28T21:47:49Z"'
    [ "$(_reason gh-1)" = "gate_hold" ]
    [ "$(_phase gh-1)" = "held" ]
    [[ "$(_text gh-1)" == "held: gate hold: "*"mother resume gh-1"*"override_open"*"since 21:47 UTC" ]]
}

@test "reason review_hold: names the command that answers it" {
    make_job rh-1 awaiting '.paused_reason = "review_hold" | .activity = "review_hold" | .paused_at = "2026-11-28T21:47:49Z"'
    [ "$(_reason rh-1)" = "review_hold" ]
    [[ "$(_text rh-1)" == "held: review hold: "*"mother resume rh-1"*"since 21:47 UTC" ]]
}

@test "reason operator_hold: names the failure and the four commands" {
    make_job oh-1 awaiting '.paused_reason = "operator_hold" | .activity = "operator_hold" | .paused_at = "2026-11-28T21:47:49Z" | .operator_hold = {failure_reason: "no_pr_no_push"}'
    [ "$(_reason oh-1)" = "operator_hold" ]
    [ "$(_text oh-1)" = "held: operator hold (no_pr_no_push): mother resume|retry|reconcile|cancel oh-1 since 21:47 UTC" ]
}

@test "reason adherence_blocked: names the PR review and the commands" {
    make_job ab-1 awaiting '.activity = "adherence_blocked" | .paused_at = "2026-11-28T21:47:49Z"'
    [ "$(_reason ab-1)" = "adherence_blocked" ]
    [[ "$(_text ab-1)" == "held: adherence blocked: "*"mother resume ab-1"*"mother cancel ab-1"*"since 21:47 UTC" ]]
}

@test "reason question: any other awaiting job is a question for the operator" {
    make_job qu-1 awaiting '.paused_at = "2026-11-28T21:47:49Z" | .question = "which db?"'
    [ "$(_reason qu-1)" = "question" ]
    [ "$(_phase qu-1)" = "held" ]
    [ "$(_text qu-1)" = "held: question for the operator since 21:47 UTC" ]
}

@test "reason supervisor_wait (ready, no gating): waiting on the supervisor pid to exit, since the resume" {
    _fake_supervisor sw-1
    make_job sw-1 ready '.resumed_at = "2026-11-28T21:47:30Z"'
    [ "$(_reason sw-1)" = "supervisor_wait" ]
    [ "$(_phase sw-1)" = "held" ]
    [[ "$(_text sw-1)" == "held: waiting on supervisor pid $SPID to exit since 21:47 UTC"* ]]
    [ "$(_sj sw-1 | jq -r '.supervisor_pid')" = "$SPID" ]
}

@test "reason supervisor_wait: an awaiting job whose old supervisor is still alive says so" {
    _fake_supervisor sw-2
    make_job sw-2 awaiting '.paused_at = "2026-11-28T21:47:49Z"'
    [ "$(_reason sw-2)" = "question" ]
    [[ "$(_text sw-2)" == *"previous run still winding down (supervisor pid $SPID)"* ]]
}

@test "reason supervisor_wait: a worker-mode dispatch request counts as the previous run still holding the job" {
    mkdir -p "$RUNNER_DIR/dispatch"
    echo '{"job":"sw-3","requested_at":"2026-11-28T21:47:30Z"}' > "$RUNNER_DIR/dispatch/sw-3.json"
    make_job sw-3 ready '.resumed_at = "2026-11-28T21:47:30Z"'
    [ "$(_reason sw-3)" = "supervisor_wait" ]
    [[ "$(_text sw-3)" == "held: waiting on the previous run to exit since 21:47 UTC"* ]]
    [ "$(_sj sw-3 | jq -r '.supervisor_pid')" = "null" ]
}

@test "a supervisor entry whose pid is dead, or that names another job, is not a supervisor" {
    "$_SUP_DIR/mother-run-job" >/dev/null 2>&1 3>&- &
    local dead=$!
    echo "$dead" >> "$SLEEPPIDS"
    # Kill only once the stand-in is really running (a signal that lands before exec is lost), with
    # SIGKILL, and never wait unbounded: teardown reaps the pid if anything goes wrong.
    _wait_until 5 _is_supervisor "$dead"
    kill -9 "$dead" 2>/dev/null || true
    wait "$dead" 2>/dev/null || true   # safe: SIGKILL of a running process cannot be ignored
    mkdir -p "$RUNNER_DIR/children"
    jq -nc --argjson p "$dead" '{pid:$p, job_id:"ds-1", started_at:"2026-09-01T00:00:00Z"}' > "$RUNNER_DIR/children/$dead.json"
    make_job ds-1 ready
    [ "$(_reason ds-1)" = "next" ]
    # a live supervisor for a different job
    _fake_supervisor ds-other
    make_job ds-2 ready
    [ "$(_reason ds-2)" = "next" ]
}

@test "reason dependency_wait: a queued job names the dependency and why" {
    make_job dw-1 queued '.dep_wait = {dep_id: "dep-9", status: "wait", reason: "dependency dep-9 is still running", checked_at: "2026-11-28T21:47:49Z"}'
    [ "$(_reason dw-1)" = "dependency_wait" ]
    [ "$(_phase dw-1)" = "held" ]
    [ "$(_text dw-1)" = "held: dependency dep-9: dependency dep-9 is still running since 21:47 UTC" ]
}

@test "reason backoff: a ready job with a future not_before counts down" {
    make_job bo-1 ready ".not_before = $(( $(date +%s) + 125 ))"
    [ "$(_reason bo-1)" = "backoff" ]
    [[ "$(_text bo-1)" == "held: rate-limit backoff, starts in "[12]" min" ]]
    # an expired not_before is nothing
    make_job bo-2 ready ".not_before = $(( $(date +%s) - 60 ))"
    [ "$(_reason bo-2)" = "next" ]
}

@test "reason drained: a ready job while the drain flag exists says dispatch is drained and why" {
    _write_drain 2026-11-28T20:15:00Z "upgrade to v9"
    make_job dr-1 ready
    [ "$(_reason dr-1)" = "drained" ]
    [ "$(_text dr-1)" = "held: dispatch drained (upgrade to v9) since 20:15 UTC" ]
    rm -f "$RUNNER_DIR/drain.json"
    [ "$(_reason dr-1)" = "next" ]
}

@test "reason drained: backoff still wins over a drain, and a queued job is waiting on its dependency, not the drain" {
    _write_drain
    make_job dr-2 ready ".not_before = $(( $(date +%s) + 300 ))"
    [ "$(_reason dr-2)" = "backoff" ]
    make_job dr-3 queued '.dep_wait = {dep_id: "x", status: "wait", reason: "dependency x is open"}'
    [ "$(_reason dr-3)" = "dependency_wait" ]
}

@test "reason ratelimit_paused: the limiter's marker for the rate-limit pause" {
    make_job rl-1 ready '.limiter = {wait: {code: "ratelimit_paused", reason: "rate-limit pause: nothing new starts", source: "dispatch", advisory: false, since: "2026-11-28T21:30:00Z"}}'
    [ "$(_reason rl-1)" = "ratelimit_paused" ]
    [ "$(_text rl-1)" = "held: rate-limit pause: nothing new starts since 21:30 UTC" ]
}

@test "reason quota_gate: a ready job held by the quota cap carries the marker's reason" {
    make_job qo-1 ready '.limiter = {wait: {code: "quota_over_cap", reason: "quota gate: 5h at 93% ≥ cap 90%", source: "dispatch", advisory: false, since: "2026-11-28T21:30:00Z"}}'
    [ "$(_reason qo-1)" = "quota_gate" ]
    [ "$(_text qo-1)" = "held: quota gate: 5h at 93% ≥ cap 90% since 21:30 UTC" ]
}

@test "reason low_disk: a ready job held by the disk guard" {
    make_job ld-1 ready '.limiter = {wait: {code: "low_disk", reason: "low disk: dispatch paused", source: "dispatch", advisory: false, since: "2026-11-28T21:30:00Z"}}'
    [ "$(_reason ld-1)" = "low_disk" ]
    [ "$(_text ld-1)" = "held: low disk: dispatch paused since 21:30 UTC" ]
}

@test "reason next: nothing holds it but the dispatch queue" {
    make_job nx-1 ready '.limiter = {wait: {code: "next", reason: "next to start", source: "dispatch", advisory: false, since: "2026-11-28T21:30:00Z"}}'
    [ "$(_reason nx-1)" = "next" ]
    [ "$(_phase nx-1)" = "waiting" ]
    [ "$(_text nx-1)" = "waiting: next to start" ]
    # no marker at all is the same thing
    make_job nx-2 ready
    [ "$(_text nx-2)" = "waiting: next to start" ]
}

@test "reason done: a terminal job is done and has no held/running text" {
    local s
    for s in succeeded failed cancelled; do
        make_job "dn-$s" "$s"
        [ "$(_reason "dn-$s")" = "done" ]
        [ "$(_phase "dn-$s")" = "done" ]
        [ "$(_text "dn-$s")" = "$s" ]
    done
}

@test "an unreadable job file still yields a waiting line instead of an error" {
    run bash -c "set -u; source '$_LIB_DIR/state.sh'; source '$_LIB_DIR/status_line.sh'; mother_job_status_json '$MOTHER_ROOT/nope.json'"
    [ "$status" -eq 0 ]
    [ "$(jq -r '.text' <<<"$output")" = "waiting: next to start" ]
}

@test "mother_job_status_line prints just the text" {
    make_job sl-1 ready
    run bash -c "set -u; source '$_LIB_DIR/state.sh'; source '$_LIB_DIR/status_line.sh'; mother_job_status_line '$JOBS_DIR/sl-1.json'"
    [ "$status" -eq 0 ]
    [ "$output" = "waiting: next to start" ]
}

# ===========================================================================
# HR-6: the limiter line carries the numbers
# ===========================================================================

@test "HR-6: a concurrency_full wait shows allowed and effective from the limiter block" {
    make_job cf-1 ready '.limiter = {wait: {code: "concurrency_full", reason: "4 of 5 running", source: "dispatch", advisory: false, since: "2026-11-28T21:30:00Z"}}'
    local block='{"v":1,"mode":"observe","concurrency":{"ceiling":5,"allowed":3,"effective":4,"state":"backoff","detail":"x"}}'
    [ "$(_reason cf-1 "$block")" = "limiter" ]
    [ "$(_text cf-1 "$block")" = "held: limiter: 4 of 5 running (allowed 3, effective 4) since 21:30 UTC" ]
}

@test "HR-6: an uncalibrated limiter says so" {
    make_job cf-2 ready '.limiter = {wait: {code: "concurrency_full", reason: "4 of 5 running", source: "dispatch", advisory: false, since: "2026-11-28T21:30:00Z"}}'
    local block='{"v":1,"mode":"observe","concurrency":{"ceiling":5,"allowed":3,"effective":4,"state":"uncalibrated","detail":"x"}}'
    [ "$(_text cf-2 "$block")" = "held: limiter: 4 of 5 running (allowed 3, effective 4, uncalibrated) since 21:30 UTC" ]
    # a calibrated state never says uncalibrated
    [[ "$(_text cf-2 '{"v":1,"concurrency":{"allowed":3,"effective":4,"state":"steady"}}')" != *uncalibrated* ]]
}

@test "HR-6: without a limiter block the numbers are simply absent" {
    make_job cf-3 ready '.limiter = {wait: {code: "concurrency_full", reason: "4 of 5 running", source: "dispatch", advisory: false, since: "2026-11-28T21:30:00Z"}}'
    [ "$(_text cf-3)" = "held: limiter: 4 of 5 running since 21:30 UTC" ]
    [ "$(_text cf-3 'null')" = "held: limiter: 4 of 5 running since 21:30 UTC" ]
    [ "$(_text cf-3 'not json')" = "held: limiter: 4 of 5 running since 21:30 UTC" ]
}

@test "HR-6: a limiter-sourced hold shows the limiter's reason and numbers; an advisory one is not a hold" {
    local block='{"v":1,"mode":"enforce","concurrency":{"allowed":2,"effective":2,"state":"ramp"}}'
    make_job lw-1 ready '.limiter = {wait: {code: "budget_pace", reason: "pace 1.4x of sustainable", source: "limiter", advisory: false, since: "2026-11-28T21:30:00Z"}}'
    [ "$(_reason lw-1 "$block")" = "limiter" ]
    [ "$(_text lw-1 "$block")" = "held: limiter: pace 1.4x of sustainable (allowed 2, effective 2) since 21:30 UTC" ]
    make_job lw-2 ready '.limiter = {wait: {code: "budget_pace", reason: "pace 1.4x of sustainable", source: "limiter", advisory: true, since: "2026-11-28T21:30:00Z"}}'
    [ "$(_text lw-2 "$block")" = "waiting: next to start" ]
}

# A limiter state.json as the tick leaves it: 4 jobs running, ceiling 5, not yet calibrated.
_limiter_state_uncalibrated() {
    local now; now=$(date +%s)
    mkdir -p "$MOTHER_ROOT/limiter"
    jq -nc --argjson now "$now" '
        {v: 1, ts: $now, ceiling: 5, allowed: 5, admissions_paused_until: 0,
         components: {backoff_level: 5, ramp_level: 5, ramp_active: false, last_cut_at: null, cut: false, distress_24h: 0, last_distress: null},
         budget: {gate: "on", stale: false, advisory: false, overage_in_use: false, reserve_pct: 15, fleet_usd_per_min: 0.5,
                  five_hour: {used_pct: 40, resets_at: ($now + 3600), k: null, k_samples: 3, calibrated: false, sustainable_pct_per_min: 1.2, projected_pct_per_min: null, pace: null},
                  seven_day: {used_pct: 10, resets_at: ($now + 86400), k: null, k_samples: 0, calibrated: false, sustainable_pct_per_min: 0.06, projected_pct_per_min: null, pace: null}},
         interactive: {state: "ok", pct_per_hour: 1, high_since: null},
         ready: [], running: [range(4)] | map({id: ("r\(.)"), class: "personal", would_hold: false, would_preempt: false, advisory: false}),
         backoff: {level: 5, last_cut_at: null, last_distress_at: null, last_raise_at: null},
         ramp: {active: false, level: 5, last_step_at: ($now - 60)}, windows: {}, distress_log: [], waiting: []}' \
        > "$MOTHER_ROOT/limiter/state.json"
}

@test "HR-6: mother list and mother status <id> show allowed/effective/uncalibrated for a job held by a full limiter" {
    unset MOTHER_LIMITER_MODE
    _limiter_state_uncalibrated
    make_job cl-1 ready '.limiter = {wait: {code: "concurrency_full", reason: "4 of 4 running", source: "dispatch", advisory: false, since: "2026-11-28T21:30:00Z"}}'
    run _m list
    [ "$status" -eq 0 ]
    [[ "$(grep '^cl-1 ' <<<"$output")" == *"held: limiter: 4 of 4 running (allowed 5, effective 4, uncalibrated)"* ]]
    run _m status cl-1
    [[ "$output" == *"Status: held: limiter: 4 of 4 running (allowed 5, effective 4, uncalibrated)"* ]]
}

# ===========================================================================
# HR-7: held behind a still-living supervisor, with the explanation
# ===========================================================================

@test "HR-7: held: waiting on supervisor pid N since the first quota_release_waiting_on_supervisor event after the resume" {
    _fake_supervisor hr7-1
    make_job hr7-1 ready '.resumed_at = "2026-11-28T21:47:30Z"'
    {
        echo '{"ts":"2026-11-28T21:40:00Z","kind":"quota_release_waiting_on_supervisor","job_id":"hr7-1"}'   # before the resume: ignored
        echo '{"ts":"2026-11-28T21:52:10Z","kind":"quota_release_waiting_on_supervisor","job_id":"hr7-1"}'
        echo '{"ts":"2026-11-28T21:50:05Z","kind":"quota_release_waiting_on_supervisor","job_id":"hr7-1"}'
        echo '{"ts":"2026-11-28T21:49:00Z","kind":"something_else","job_id":"hr7-1"}'
    } > "$EVENTS_DIR/hr7-1.jsonl"
    [ "$(_text hr7-1)" = "held: waiting on supervisor pid $SPID to exit since 21:50 UTC" ]
}

@test "HR-7: with no such event the time is the resume time" {
    _fake_supervisor hr7-2
    make_job hr7-2 ready '.resumed_at = "2026-11-28T21:47:30Z"'
    echo '{"ts":"2026-11-28T21:50:00Z","kind":"worker_started","job_id":"hr7-2"}' > "$EVENTS_DIR/hr7-2.jsonl"
    [ "$(_text hr7-2)" = "held: waiting on supervisor pid $SPID to exit since 21:47 UTC" ]
}

@test "HR-7: mother status <id> adds the explanation naming the event and says Mother never starts a second run" {
    _fake_supervisor hr7-3
    make_job hr7-3 ready '.resumed_at = "2026-11-28T21:47:30Z"'
    run _m status hr7-3
    [ "$status" -eq 0 ]
    [[ "$output" == *"Status: held: waiting on supervisor pid $SPID to exit since 21:47 UTC"* ]]
    [[ "$output" == *"quota_release_waiting_on_supervisor"* ]]
    [[ "$output" == *"second run"* ]]
}

@test "HR-7: no explanation line for a job that is not held behind a supervisor" {
    make_job hr7-4 ready
    run _m status hr7-4
    [[ "$output" == *"Status: waiting: next to start"* ]]
    [[ "$output" != *"quota_release_waiting_on_supervisor"* ]]
}

@test "HR-7: mother list shows the supervisor wait for a ready job with a live supervisor" {
    _fake_supervisor hr7-5
    make_job hr7-5 ready '.resumed_at = "2026-11-28T21:47:30Z"'
    run _m list
    [[ "$(grep '^hr7-5 ' <<<"$output")" == *"held: waiting on supervisor pid $SPID to exit since 21:47 UTC"* ]]
}

# ===========================================================================
# HR-8: a supervisor that outlives the job's state is flagged
# ===========================================================================

@test "HR-8: a supervisor alive past the threshold after the state began is flagged in the text, with outlived_s" {
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=60
    _fake_supervisor ol-1
    make_job ol-1 ready ".resumed_at = \"$(_ago 1200)\""
    run _sj ol-1
    [[ "$(jq -r '.text' <<<"$output")" == *"⚠ supervisor has outlived the job's ready state by 20 min"* ]]
    jq -e '(.outlived_s | type) == "number" and .outlived_s >= 1199 and .outlived_s < 1300' <<<"$output" >/dev/null
}

@test "HR-8: below the threshold nothing is flagged" {
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=100000
    _fake_supervisor ol-2
    make_job ol-2 ready ".resumed_at = \"$(_ago 1200)\""
    [[ "$(_text ol-2)" != *"outlived"* ]]
    [[ "$(_text ol-2)" != *"⚠"* ]]
}

@test "HR-8: the default threshold is ten minutes" {
    unset MOTHER_SUPERVISOR_OUTLIVE_WARN_S
    _fake_supervisor ol-3
    make_job ol-3 ready ".resumed_at = \"$(_ago 300)\""
    [[ "$(_text ol-3)" != *"outlived"* ]]
    make_job ol-3 ready ".resumed_at = \"$(_ago 900)\""
    [[ "$(_text ol-3)" == *"⚠ supervisor has outlived"* ]]
}

@test "HR-8: an awaiting job's clock starts at paused_at" {
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=60
    _fake_supervisor ol-4
    make_job ol-4 awaiting ".paused_at = \"$(_ago 1200)\""
    [[ "$(_text ol-4)" == *"⚠ supervisor has outlived the job's awaiting state by 20 min"* ]]
}

@test "HR-8: a terminal job with a live supervisor is called out, with the pid" {
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=60
    _fake_supervisor ol-5
    make_job ol-5 succeeded ".finished_at = \"$(_ago 1200)\""
    local t; t=$(_text ol-5)
    [[ "$t" == "succeeded; supervisor pid $SPID still alive 20 min after the job finished" ]]
    # ... and not flagged inside the threshold
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=100000
    [ "$(_text ol-5)" = "succeeded" ]
}

@test "HR-8: a running job is never flagged, however long its supervisor has lived" {
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=1
    _fake_supervisor ol-6
    make_job ol-6 running ".started_at = \"$(_ago 5000)\" | .resumed_at = \"$(_ago 5000)\""
    [[ "$(_text ol-6)" != *"outlived"* ]]
    [ "$(_sj ol-6 | jq -r '.outlived_s')" = "null" ]
}

@test "HR-8: mother list and mother status <id> show the flag" {
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=60
    _fake_supervisor ol-7
    make_job ol-7 ready ".resumed_at = \"$(_ago 1200)\""
    run _m list
    [[ "$(grep '^ol-7 ' <<<"$output")" == *"⚠ supervisor has outlived"* ]]
    run _m status ol-7
    [[ "$output" == *"⚠ supervisor has outlived"* ]]
}

@test "mother list: a plain terminal job has no status text, a terminal job with a live supervisor does" {
    make_job term-1 succeeded
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=60
    _fake_supervisor term-2
    make_job term-2 succeeded ".finished_at = \"$(_ago 1200)\""
    run _m list
    [[ "$(grep '^term-1 ' <<<"$output")" == *"test job" ]]
    [[ "$(grep '^term-2 ' <<<"$output")" == *"supervisor pid $SPID still alive"* ]]
}

# ===========================================================================
# runner/status-lines.json
# ===========================================================================

@test "status-lines tick publishes the incident job, other non-terminal jobs, and live-supervisor terminal jobs; omits quiet terminal jobs" {
    _incident
    local inc_pid="$SPID"
    make_job sl-ready ready
    make_job sl-done succeeded
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=60
    _fake_supervisor sl-term
    make_job sl-term succeeded ".finished_at = \"$(_ago 1200)\""

    MOTHER_STATUS_LINES_INTERVAL=0 run mother-runner --status-lines-tick 3>&-
    [ "$status" -eq 0 ]
    local f="$RUNNER_DIR/status-lines.json"
    [ -s "$f" ]
    jq -e '(.updated_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T")) and (.jobs | type) == "object"' "$f" >/dev/null
    [ "$(jq -r --arg id "$INC" '.jobs[$id].reason' "$f")" = "gates_running" ]
    [[ "$(jq -r --arg id "$INC" '.jobs[$id].text' "$f")" == "running: gates of the previous run (supervisor pid $inc_pid)"* ]]
    [ "$(jq -r '.jobs["sl-ready"].reason' "$f")" = "next" ]
    [ "$(jq -r '.jobs["sl-ready"].text' "$f")" = "waiting: next to start" ]
    [ "$(jq -r '.jobs["sl-done"] // "absent"' "$f")" = "absent" ]
    [[ "$(jq -r '.jobs["sl-term"].text' "$f")" == *"still alive"* ]]
}

@test "status-lines tick: the incident job's published text carries the live supervisor, not the stale marker" {
    _incident
    MOTHER_STATUS_LINES_INTERVAL=0 run mother-runner --status-lines-tick 3>&-
    [ "$status" -eq 0 ]
    local t; t=$(jq -r --arg id "$INC" '.jobs[$id].text' "$RUNNER_DIR/status-lines.json")
    [[ "$t" == "running: gates of the previous run (supervisor pid $SPID)"* ]]
    [[ "$t" != *"next to start"* ]]
}

@test "status-lines tick: a job that finishes disappears on the next tick" {
    make_job sl-gone ready
    MOTHER_STATUS_LINES_INTERVAL=0 mother-runner --status-lines-tick 3>&-
    [ "$(jq -r '.jobs["sl-gone"].reason' "$RUNNER_DIR/status-lines.json")" = "next" ]
    make_job sl-gone succeeded
    MOTHER_STATUS_LINES_INTERVAL=0 mother-runner --status-lines-tick 3>&-
    [ "$(jq -r '.jobs["sl-gone"] // "absent"' "$RUNNER_DIR/status-lines.json")" = "absent" ]
}

@test "status-lines tick: respects its interval and never writes a job document" {
    make_job sl-int ready
    local before; before=$(shasum "$JOBS_DIR/sl-int.json")
    MOTHER_STATUS_LINES_INTERVAL=0 mother-runner --status-lines-tick 3>&-
    [ "$(shasum "$JOBS_DIR/sl-int.json")" = "$before" ]
    local first; first=$(jq -r '.updated_at' "$RUNNER_DIR/status-lines.json")
    make_job sl-int2 ready
    MOTHER_STATUS_LINES_INTERVAL=3600 mother-runner --status-lines-tick 3>&-
    [ "$(jq -r '.jobs["sl-int2"] // "absent"' "$RUNNER_DIR/status-lines.json")" = "absent" ]
    [ "$(jq -r '.updated_at' "$RUNNER_DIR/status-lines.json")" = "$first" ]
}


# ===========================================================================
# Perri round 1: truthfulness edges, timestamps, the terminal fast path
# ===========================================================================

@test "a running job with no known supervisor says it is starting, not that a worker is running" {
    make_job st-1 running ".started_at = \"$(_ago 30)\""
    [ "$(_text st-1)" = "running: starting" ]
    [ "$(_reason st-1)" = "worker" ]
    _fake_supervisor st-1
    [[ "$(_text st-1)" == "running: worker (first attempt)"* ]]
}

@test "the status object carries the state it was derived for" {
    make_job sk-1 running ".started_at = \"$(_ago 30)\""
    [ "$(_sj sk-1 | jq -r '.state')" = "running" ]
    make_job sk-2 succeeded
    [ "$(_sj sk-2 | jq -r '.state')" = "succeeded" ]
    make_job sk-3 ready
    [ "$(_sj sk-3 | jq -r '.state')" = "ready" ]
}

@test "ready by the supervisor's own continuation write: since is the continuation_queued time, not an old resumed_at or created_at" {
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=600
    _fake_supervisor cn-1
    make_job cn-1 ready '.resumed_at = "2026-09-01T10:00:00Z" | .created_at = "2026-08-01T10:00:00Z" | .activity = "continuation"'
    echo "{\"ts\":\"$(_ago 30)\",\"kind\":\"continuation_queued\",\"job_id\":\"cn-1\"}" > "$EVENTS_DIR/cn-1.jsonl"
    run _sj cn-1
    [ "$(jq -r '.reason' <<<"$output")" = "supervisor_wait" ]
    jq -e '(.outlived_s | type) == "number" and .outlived_s >= 29 and .outlived_s < 120' <<<"$output" >/dev/null
    [[ "$(jq -r '.text' <<<"$output")" != *"outlived"* ]]
    [ "$(jq -r '.since' <<<"$output")" != "2026-09-01T10:00:00Z" ]
    # ... and it does become a warning once the continuation has really waited that long.
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=60
    echo "{\"ts\":\"$(_ago 1200)\",\"kind\":\"continuation_queued\",\"job_id\":\"cn-1\"}" > "$EVENTS_DIR/cn-1.jsonl"
    [[ "$(_text cn-1)" == *"outlived the job's ready state by 20 min"* ]]
}

@test "ready with a live supervisor and no known time of the transition: no since, no outlived_s, no warning" {
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=1
    _fake_supervisor cn-2
    make_job cn-2 ready '.created_at = "2026-08-01T10:00:00Z" | del(.resumed_at)'
    run _sj cn-2
    [ "$(jq -r '.since' <<<"$output")" = "null" ]
    [ "$(jq -r '.outlived_s' <<<"$output")" = "null" ]
    [[ "$(jq -r '.text' <<<"$output")" != *"outlived"* ]]
    [ "$(jq -r '.reason' <<<"$output")" = "supervisor_wait" ]
}

@test "ysince: with no resumed_at an old quota_release_waiting_on_supervisor event is not matched" {
    _fake_supervisor ys-1
    make_job ys-1 ready 'del(.resumed_at)'
    echo '{"ts":"2026-01-01T00:00:00Z","kind":"quota_release_waiting_on_supervisor","job_id":"ys-1"}' > "$EVENTS_DIR/ys-1.jsonl"
    [ "$(_sj ys-1 | jq -r '.since')" = "null" ]
    [[ "$(_text ys-1)" != *"since 00:00 UTC"* ]]
}

@test "terminal fast path: with the supervisor index loaded a quiet terminal job prints just its state, and a terminal job with a live supervisor still gets the full text" {
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=60
    make_job tf-1 succeeded
    make_job tf-2 succeeded ".finished_at = \"$(_ago 1200)\""
    _fake_supervisor tf-2
    run bash -c "set -u; source '$_LIB_DIR/state.sh'; source '$_LIB_DIR/status_line.sh'; mother_supervisor_index_load
        mother_job_status_json '$JOBS_DIR/tf-1.json'; mother_job_status_json '$JOBS_DIR/tf-2.json'"
    [ "$status" -eq 0 ]
    [ "$(sed -n 1p <<<"$output" | jq -r '.text')" = "succeeded" ]
    [ "$(sed -n 1p <<<"$output" | jq -r '.phase')" = "done" ]
    [[ "$(sed -n 2p <<<"$output" | jq -r '.text')" == *"supervisor pid $SPID still alive"* ]]
}

@test "terminal fast path: a quiet terminal job never runs the derivation program" {
    make_job tf-3 failed
    local real_jq; real_jq=$(command -v jq)
    cat > "$_MOCK_BIN/jq" <<JQ
#!/usr/bin/env bash
case "\$*" in *res\(*) echo DERIVATION-RAN >> "$MOTHER_ROOT/derivation.log" ;; esac
exec "$real_jq" "\$@"
JQ
    chmod +x "$_MOCK_BIN/jq"
    run bash -c "set -u; source '$_LIB_DIR/state.sh'; source '$_LIB_DIR/status_line.sh'; mother_supervisor_index_load; mother_job_status_json '$JOBS_DIR/tf-3.json'"
    rm -f "$_MOCK_BIN/jq"
    [ "$(jq -r '.text' <<<"$output")" = "failed" ]
    [ ! -e "$MOTHER_ROOT/derivation.log" ]
}

@test "status-lines tick: each published object says which state it was derived for" {
    make_job sl-1 running ".started_at = \"$(_ago 30)\""
    MOTHER_STATUS_LINES_INTERVAL=0 mother-runner --status-lines-tick 3>&-
    [ "$(jq -r '.jobs["sl-1"].state' "$RUNNER_DIR/status-lines.json")" = "running" ]
}

@test "supervisor index: a truncated entry does not hide the entries after it" {
    make_job si-1 succeeded
    make_job si-2 succeeded
    make_job si-3 succeeded
    mkdir -p "$RUNNER_DIR/children"
    echo '{"pid":1,"job_id":"si-1"}' > "$RUNNER_DIR/children/1.json"
    printf '{"pid":2,"job_i' > "$RUNNER_DIR/children/2.json"
    echo '{"pid":3,"job_id":"si-3"}' > "$RUNNER_DIR/children/3.json"
    run bash -c "set -u; source '$_LIB_DIR/state.sh'; source '$_LIB_DIR/status_line.sh'; mother_supervisor_index_load; echo \"[\$MOTHER_SV_INDEX]\""
    [ "$status" -eq 0 ]
    [[ "$output" == *" si-1 "* ]]
    [[ "$output" == *" si-3 "* ]]
    [[ "$output" != *"si-2"* ]]
}
