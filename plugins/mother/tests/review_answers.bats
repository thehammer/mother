#!/usr/bin/env bats
# review_answers.bats — every blocking review finding needs an answer before a
# job reports ready.
#
# The contract:
#   * observe mode: a wave with blocking findings gives the worker ONE answer
#     turn in its own session (`mother finding answer <id> --fixed|--dismissed`),
#     without running the lenses again. A finding still unanswered holds the job
#     (awaiting/review_hold). MOTHER_LENSES_OBSERVE_FIX=0 turns off the turn and
#     the hold; the outcome is still recorded and shown.
#   * `.review_wave.outcome` is one of unanswered, not_run, incomplete,
#     not_applicable, answered, clean, and reaches the `succeeded` event, `mother
#     list`, `mother status` and the PR body. Reviews that did not run never hold.
#   * enforce mode keeps its loop, cap, hold and draft behaviour; answers are
#     recorded there too.
#
# Observable contract asserted here (job JSON, events, the answers side file,
# claude's argv/stdin, `mother finding|status|list` output, the PR fixture and gh
# call log) — not how mother-run-job is wired. Harness: review_wave_helper.bash
# (see the top of review_wave.bats). Finding ids are whatever merge-findings
# assigned; tests read them from merged.json by summary.

bats_require_minimum_version 1.5.0
load 'test_helper'
load 'gh_mock'
load 'review_wave_helper'

RA_REASON="REASON_MARKER_9f3a the caller already validates this input"
RA_BODY="ORIGINAL_BODY_TEXT"

setup() {
    unset MOTHER_LENSES_OBSERVE_FIX MOTHER_GATES_OBSERVE_FIX MOTHER_REWORK_ADVANCE_CHECK_ENABLED
    _rw_setup
    _ra_install_worker_lib
}

teardown() { _rw_teardown; }

# ---------------------------------------------------------------------------
# Harness: what a scripted worker turn can call

_ra_install_worker_lib() {
    cat > "$MOTHER_ROOT/ra-worker.sh" <<'LIB'
# Sourced by a scripted worker turn (cwd = the job's work dir; $ROOT and $BR set;
# MOTHER_JOB_ID / MOTHER_LIVE_ROOT are the real worker environment).
_job() { jq -r "$1" "$ROOT/jobs/$MOTHER_JOB_ID.json"; }
_fid() { # <summary> — the finding's id in the current cycle
    jq -r --arg s "$1" '.actionable[] | select(.summary == $s) | .id' \
        "$ROOT/crew/$MOTHER_JOB_ID/wave/c$(_job .review_wave.cycle)/merged.json"
}
_finding() { # mother finding ..., recording output and exit status
    local rc=0
    mother finding "$@" >>"$ROOT/ra-finding.log" 2>&1 || rc=$?
    echo "$rc" >>"$ROOT/ra-rc.log"
}
_try() { # <name> args... — one call whose status and output the test inspects
    local name="$1" rc=0
    shift
    mother finding "$@" >"$ROOT/ra-try.$name" 2>&1 || rc=$?
    echo "$rc" >"$ROOT/ra-try.$name.rc"
}
_commit() { echo "// $1" >> app/Foo.php; git add app/Foo.php; git commit -q -m "$1"; }
_push() { git push -q origin "HEAD:refs/heads/$BR" >/dev/null 2>&1; }
_wait_release() { while [ -d "$ROOT" ] && [ ! -f "$ROOT/release" ]; do sleep 0.2; done; }
LIB
}

# _ra_behave <n> <snippet> — script worker invocation <n> with the helpers above.
_ra_behave() {
    _rw_behave "$1" ". \"\$ROOT/ra-worker.sh\"
$2"
}

# _ra_fixes <summary> — the turn that fixes, pushes and answers `fixed`.
_ra_fixes() {
    printf 'fid=$(_fid "%s"); _commit "fix the finding"; _push; _finding answer "$fid" --fixed' "$1"
}
# _ra_dismisses <summary> <reason>
_ra_dismisses() {
    printf 'fid=$(_fid "%s"); _finding answer "$fid" --dismissed --reason "%s"' "$1" "$2"
}

# _ra_answers_ok — every scripted `mother finding` call ran and succeeded.
_ra_answers_ok() {
    cat "$MOTHER_ROOT/ra-finding.log" 2>/dev/null || true
    [ -s "$MOTHER_ROOT/ra-rc.log" ]
    _rw_assert_not grep -qv '^0$' "$MOTHER_ROOT/ra-rc.log"
}

# ---------------------------------------------------------------------------
# Harness: jobs and findings

# _ra_lenses [jq] — the default lenses in observe mode, adjusted.
_ra_lenses() { _rw_lenses ".mode = \"observe\" | ${1:-.}"; }

# _ra_job <id> [lenses-json] [gates-mode] [extra-jq] — a PR job, observe lenses.
_ra_job() {
    local id="$1" lenses="${2:-}" gm="${3:-observe}" extra="${4:-.}"
    [ -n "$lenses" ] || lenses=$(_ra_lenses)
    _rw_pr "$id"
    gh_mock_set_pr_body "$RW_PR" "$RA_BODY"
    _rw_job "$id" "$(_rw_crew "$lenses" "$gm")" "$extra"
}

# _ra_blocking_job <id> — the standard case: correctness blocks on a cody finding.
_ra_blocking_job() {
    _rw_lens_reply correctness "[$(_rw_cody_finding)]"
    _ra_job "$1"
}

# _ra_at <line> <summary> [target] — a blocking finding at app/Foo.php:<line>
# (lines more than 3 apart are never merged into one).
_ra_at() {
    _rw_finding f1 "${3:-cody}" blocking "app/Foo.php:$1" "$2" "DETAIL_$2"
}

_ra_conservative() {
    cat > "$_MOCK_BIN/bishop" <<'BISHOP'
#!/usr/bin/env bash
if [ "${1:-}" = "get" ] && [ "${2:-}" = "posture" ]; then
    echo "conservative"
fi
exit 0
BISHOP
    chmod +x "$_MOCK_BIN/bishop"
    export MOTHER_POSTURE_ENABLED=1
}

_ra_api_error_result() {
    printf '%s\n' '{"type":"result","subtype":"success","is_error":true,"api_error_status":429,"result":"API Error: 429 rate_limit_error","total_cost_usd":0,"modelUsage":{}}' \
        > "$MOTHER_ROOT/result-429.jsonl"
}

# ---------------------------------------------------------------------------
# Harness: views and assertions

# _ra_fid <id> <summary> [cycle]
_ra_fid() {
    jq -r --arg s "$2" '.actionable[] | select(.summary == $s) | .id' \
        "$MOTHER_ROOT/crew/$1/wave/c${3:-1}/merged.json"
}

_ra_block() { gh_mock_last_body "$RW_PR" | _rw_block; }

# _ra_entry <block> <lens> <summary> — that finding's entry in the PR block: its
# line and any continuation lines up to the next finding or section.
_ra_entry() {
    printf '%s\n' "$1" | awk -v s="[$2] $3" '
        index($0, s) { f = 1; print; next }
        f && (/^[[:space:]]*$/ || /\[[a-z,-]+\] / || /^_?Reviewed at/) { f = 0 }
        f { print }'
}

# _ra_line <block> <lens-tag> <finding-id> <state> — the whole entry of a finding
# that is not fixed: lens, severity and id, nothing else.
_ra_line() {
    echo "want line: - [$2] blocking $3 — $4"
    printf '%s\n' "$1"
    printf '%s\n' "$1" | grep -qxF -- "- [$2] blocking $3 — $4"
}

# _ra_no_body_text <marker>... — none of these is anywhere in the PR body.
_ra_no_body_text() {
    local body m; body=$(gh_mock_last_body "$RW_PR")
    for m in "$@"; do
        echo "PR body must not contain: $m"
        [[ "$body" != *"$m"* ]]
    done
}

# _ra_one_block — exactly one review block, and the author's text is kept.
_ra_one_block() {
    local body; body=$(gh_mock_last_body "$RW_PR")
    [ "$(printf '%s\n' "$body" | grep -c '<!-- mother:review -->')" = "1" ]
    [ "$(printf '%s\n' "$body" | grep -c '<!-- /mother:review -->')" = "1" ]
    [[ "$body" == *"$RA_BODY"* ]]
}

# _ra_body_untouched — observe mode left the PR body alone.
_ra_body_untouched() {
    [ -z "$(_rw_edit_calls)" ]
    [ "$(gh_mock_pr_body "$RW_PR")" = "$RA_BODY" ]
}

# _ra_no_draft_change — observe never drafts or readies the PR.
_ra_no_draft_change() {
    [ -z "$(_rw_undo_calls)" ]
    [ -z "$(_rw_ready_calls)" ]
    [ "$(gh_mock_pr_draft "$RW_PR")" = "false" ]
}

# _ra_status_section <id> — the review wave section of `mother status`.
_ra_status_section() {
    mother status "$1" | awk '/^=== review wave ===/ { f = 1; next } /^===/ { f = 0 } f'
}

_ra_list_line() { mother list | grep -F -- "$1"; }

_ra_no_list_marker() {
    local line; line=$(_ra_list_line "$1")
    [ -n "$line" ]
    [[ "$line" != *"[REVIEWS-NOT-RUN]"* ]]
    [[ "$line" != *"[REVIEWS-INCOMPLETE]"* ]]
    [[ "$line" != *"[REVIEW-UNANSWERED]"* ]]
}

# _ra_succeeded <id> <jq> — exactly one succeeded event, and its detail matches.
_ra_succeeded() {
    [ "$(_rw_job_json "$1" '.state')" = "succeeded" ]
    _rw_ev "$1" "[.[] | select(.kind == \"succeeded\") | .detail] | length == 1 and (.[0] | $2)"
}

# _ra_outcome <id> <outcome>
_ra_outcome() {
    echo "state=$(_rw_job_json "$1" '.state') outcome=$(_rw_job_json "$1" '.review_wave.outcome')"
    [ "$(_rw_job_json "$1" '.review_wave.outcome')" = "$2" ]
    _rw_ev "$1" "[.[] | select(.kind == \"review_wave_completed\") | .detail.outcome] | last == \"$2\""
}

# _ra_held <id> — held for the operator with the review_hold decision.
_ra_held() {
    echo "state=$(_rw_job_json "$1" '.state') activity=$(_rw_job_json "$1" '.activity')"
    [ "$(_rw_job_json "$1" '.state')" = "awaiting" ]
    [ "$(_rw_job_json "$1" '.activity')" = "review_hold" ]
    [ "$(_rw_job_json "$1" '.paused_reason')" = "review_hold" ]
    [ "$(_rw_job_json "$1" '.review_wave.status')" = "held" ]
    [ "$(_rw_job_json "$1" '.decision.kind')" = "review_hold" ]
    [ "$(_rw_job_json "$1" '.decision.resolved_at')" = "null" ]
    _rw_ev "$1" '[.[] | select(.kind == "succeeded" or .kind == "failed")] | length == 0'
}

_ra_answer_turns() {
    jq -s '[.[] | select(.kind == "review_rework_started" and .detail.purpose == "answer")] | length' "$EVENTS_DIR/$1.jsonl"
}

# _ra_no_answer_turn <id> — one worker run only, and no turn was started.
_ra_no_answer_turn() {
    [ "$(_rw_workers)" = "1" ]
    [ "$(_ra_answer_turns "$1")" = "0" ]
    _rw_ev "$1" '[.[] | select(.kind == "review_rework_started")] | length == 0'
}

# _ra_wait_spawns <id> <n> — <n> workers have been spawned and recorded.
_ra_wait_spawns() {
    local i c
    for i in $(seq 1 150); do
        c=$(grep -c '"kind":"worker_spawned"' "$EVENTS_DIR/$1.jsonl" 2>/dev/null || true)
        [ "${c:-0}" -ge "$2" ] && return 0
        kill -0 "$GL_BG_PID" 2>/dev/null || return 1
        sleep 0.2
    done
    return 1
}

# _ra_to_answer_turn <id> — background run, stopped inside the (blocked) turn.
_ra_to_answer_turn() {
    _rw_bg_run "$1"
    _rw_wait_activity "$1" review_rework
    _ra_wait_spawns "$1" "${2:-2}"
    sleep 1
}

_ra_edit_job() {
    local merged
    merged=$(jq "$2" "$JOBS_DIR/$1.json") && printf '%s' "$merged" > "$JOBS_DIR/$1.json"
}

# ---------------------------------------------------------------------------
# 1. fixed

@test "observe: a blocking finding the worker fixes, pushes and answers as fixed ends succeeded and answered, after one answer turn and one wave cycle" {
    local id="ra-01"
    _ra_blocking_job "$id"
    local reviewed; reviewed=$(_rw_head "feature/rw-$id")
    _ra_behave 2 "_wait_release
$(_ra_fixes "$RW_SUM_CODY")
_finding list"

    _ra_to_answer_turn "$id"
    [ "$(_rw_job_json "$id" '.state')" = "running" ]
    [ "$(_rw_job_json "$id" '.review_wave.answer_turn | [.cycle, .state] | tostring')" = '[1,"started"]' ]
    _rw_finish

    _ra_answers_ok
    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    [ "$(_rw_workers)" = "2" ]
    # The same session, told what to answer and how.
    local sid fid fixed
    sid=$(_rw_argv_flag 1 --session-id)
    [ -n "$sid" ]
    [ "$(_rw_argv_flag 2 --resume)" = "$sid" ]
    fid=$(_ra_fid "$id" "$RW_SUM_CODY")
    [ -n "$fid" ]
    local want
    for want in "$fid" "$RW_SUM_CODY" "$RW_DET_CODY" "correctness" "app/Foo.php:3" \
        "mother finding answer" "--fixed" "--dismissed" "--reason" "feature/rw-$id"; do
        echo "prompt must contain: $want"
        grep -qF -- "$want" "$MOTHER_ROOT/stdin.2"
    done
    grep -qi 'second PR' "$MOTHER_ROOT/stdin.2"
    # `mother finding list` names the finding.
    grep -qF "$fid" "$MOTHER_ROOT/ra-finding.log"

    # The lenses are not run again.
    [ "$(_rw_rv_count perri-lens.correctness)" = "1" ]
    [ "$(_rw_rv_count archie)" = "1" ]
    _rw_ev "$id" '[.[] | select(.kind == "review_cycle_started")] | length == 1'

    fixed=$(_rw_head "feature/rw-$id")
    [ "$fixed" != "$reviewed" ]
    [ "$(_rw_job_json "$id" '.review_wave.status')" = "observed" ]
    _ra_outcome "$id" answered
    jq -e --arg f "$fid" --arg full "$fixed" '.review_wave.findings as $x
        | ($x | length) == 1 and $x[0].id == $f and $x[0].lenses == ["correctness"] and $x[0].target == "cody"
          and $x[0].answer == "fixed" and ($x[0].commit | length) >= 7 and ($x[0].commit as $c | $full | startswith($c))' \
        "$JOBS_DIR/$id.json" >/dev/null
    jq -e '.review_wave.answers == {fixed: 1, dismissed: 0, unanswered: 0}' "$JOBS_DIR/$id.json" >/dev/null
    jq -e '(.review_wave.not_run // []) == []' "$JOBS_DIR/$id.json" >/dev/null
    [ "$(_rw_job_json "$id" '.review_wave.answer_turn | [.cycle, .state] | tostring')" = '[1,"completed"]' ]
    [ "$(_rw_job_json "$id" '[.current_tier, .escalation_count, .retry_count] | tostring')" = '["tier_0",0,0]' ]

    _rw_ev "$id" '[.[] | select(.kind == "review_rework_started") | .detail] as $r
        | ($r | length) == 1 and $r[0].purpose == "answer" and $r[0].cycle == 1
          and $r[0].session_id == "'"$sid"'" and ($r[0] | has("findings"))'
    _rw_ev "$id" '[.[] | select(.kind == "review_answers_recorded") | .detail | {cycle, fixed, dismissed, unanswered}]
        == [{cycle: 1, fixed: 1, dismissed: 0, unanswered: 0}]'
    _rw_ev "$id" '[.[] | select(.kind == "review_wave_completed") | .detail | {cycles, status, outcome}]
        == [{cycles: 1, status: "observed", outcome: "answered"}]'
    _ra_succeeded "$id" '.review == "answered" and (has("reviews_not_run") | not) and (has("dismissed") | not)'
    _rw_ev "$id" '[.[] | select(.kind == "decision_opened" or .kind == "awaiting_input")] | length == 0'

    # The gates ran again, on the new head, because the turn moved it.
    _rw_ev "$id" '[.[] | select(.kind == "gates_started") | .detail.head_sha] == ["'"$reviewed"'", "'"$fixed"'"]'

    # PR body: fixed with its commit, and the reviewed commit the fix came after.
    _ra_one_block
    local block entry
    block=$(_ra_block)
    entry=$(_ra_entry "$block" correctness "$RW_SUM_CODY")
    printf '%s\n' "$entry" | grep -E "fixed in \`?${fixed:0:7}" >/dev/null
    printf '%s\n' "$block" | grep -E "Reviewed at \`?${reviewed:0:7}[0-9a-f]*\`?\. Fixes made after that commit were not reviewed again by the lenses\." >/dev/null
    [[ "$block" != *"Do not merge yet"* ]]
    [[ "$block" != *"never block"* ]]
    _ra_no_draft_change

    # mother status: the outcome first, then the finding's answer.
    local section; section=$(_ra_status_section "$id")
    echo "$section"
    printf '%s\n' "$section" | head -1 | grep -i 'answered' >/dev/null
    printf '%s\n' "$section" | grep -E "(^|[^a-z0-9])$fid([^0-9]|$)" | grep -i 'fixed' >/dev/null
    [[ "$section" != *"never blocks"* ]]
    _ra_no_list_marker "$id"

    _rw_assert_no_text "$id" "$RW_SUM_CODY" "$RW_DET_CODY" "$RW_CLAIM_MARKER"
    _rw_contract "$id"
}

# ---------------------------------------------------------------------------
# 2. dismissed

@test "observe: a dismissal with a reason answers the finding; the PR body shows only lens, severity and id, and the reason stays out of the body, job JSON and events, and gates do not run again" {
    local id="ra-02"
    _ra_blocking_job "$id"
    local reviewed; reviewed=$(_rw_head "feature/rw-$id")
    # Answering again replaces the earlier answer.
    _ra_behave 2 "fid=\$(_fid \"$RW_SUM_CODY\"); _finding answer \"\$fid\" --fixed
$(_ra_dismisses "$RW_SUM_CODY" "$RA_REASON")"
    _rw_run "$id"

    [ "$(_rw_workers)" = "2" ]
    local fid; fid=$(_ra_fid "$id" "$RW_SUM_CODY")
    _ra_outcome "$id" answered
    jq -e '.review_wave.answers == {fixed: 0, dismissed: 1, unanswered: 0}' "$JOBS_DIR/$id.json" >/dev/null
    jq -e --arg f "$fid" '[.review_wave.findings[] | {id, answer}] == [{id: $f, answer: "dismissed"}]' \
        "$JOBS_DIR/$id.json" >/dev/null
    _rw_ev "$id" '[.[] | select(.kind == "review_answers_recorded") | .detail | {cycle, fixed, dismissed, unanswered}]
        == [{cycle: 1, fixed: 0, dismissed: 1, unanswered: 0}]'
    _ra_succeeded "$id" '.review == "answered"'

    # The side file, beside (not inside) the wave directory.
    jq -e --arg f "$fid" --arg r "$RA_REASON" '.cycle == 1 and (.answers | keys) == [$f]
        and .answers[$f].answer == "dismissed" and .answers[$f].reason == $r
        and .answers[$f].commit == null and (.answers[$f].at | length) > 0' \
        "$MOTHER_ROOT/crew/$id/answers/c1.json" >/dev/null

    # HEAD did not move: one gate pass only.
    [ "$(_rw_head "feature/rw-$id")" = "$reviewed" ]
    _rw_ev "$id" '[.[] | select(.kind == "gates_started")] | length == 1'

    _ra_one_block
    local block; block=$(_ra_block)
    _ra_line "$block" correctness "$fid" dismissed
    [[ "$block" == *"mother status $id"* ]]
    _ra_no_body_text "$RW_SUM_CODY" "$RW_DET_CODY" REASON_MARKER_9f3a
    [[ "$block" != *"Fixes made after that commit"* ]]
    [[ "$block" != *"Do not merge yet"* ]]
    _ra_no_draft_change
    _rw_assert_no_text "$id" "REASON_MARKER_9f3a" "$RW_SUM_CODY" "$RW_DET_CODY"
}

@test "a dismissal reason is stored as one line of at most 300 characters and cannot forge or close the PR block" {
    local id="ra-03"
    _ra_blocking_job "$id"
    _ra_behave 2 "fid=\$(_fid \"$RW_SUM_CODY\")
long=\$(printf 'x%.0s' \$(seq 1 500))
reason=\$(printf 'FIRST_MARK\nSECOND_MARK\t\033[31mTHIRD_MARK <!-- /mother:review --> <!-- mother:review --> %s' \"\$long\")
_finding answer \"\$fid\" --dismissed --reason \"\$reason\""
    _rw_run "$id"

    _ra_answers_ok
    _ra_outcome "$id" answered
    jq -e '[.answers[]][0].reason
        | length <= 300 and length > 100
          and (test("[\u0000-\u001f\u007f]") | not)
          and (contains("<!--") | not) and (contains("-->") | not)
          and contains("FIRST_MARK") and contains("SECOND_MARK") and contains("THIRD_MARK")' \
        "$MOTHER_ROOT/crew/$id/answers/c1.json" >/dev/null
    _ra_one_block
    _ra_line "$(_ra_block)" correctness "$(_ra_fid "$id" "$RW_SUM_CODY")" dismissed
    _ra_no_body_text FIRST_MARK SECOND_MARK THIRD_MARK
    _rw_assert_no_text "$id" FIRST_MARK SECOND_MARK
}

# ---------------------------------------------------------------------------
# 3. silence -> hold

@test "observe: a worker that answers nothing gets exactly one answer turn and the job is held, saying do not merge" {
    local id="ra-04"
    _ra_blocking_job "$id"
    _rw_run "$id"

    _ra_held "$id"
    [ "$(_rw_workers)" = "2" ]
    [ "$(_ra_answer_turns "$id")" = "1" ]
    local fid; fid=$(_ra_fid "$id" "$RW_SUM_CODY")
    _ra_outcome "$id" unanswered
    jq -e '.review_wave.answers == {fixed: 0, dismissed: 0, unanswered: 1}' "$JOBS_DIR/$id.json" >/dev/null
    jq -e --arg f "$fid" '[.review_wave.findings[] | {id, answer}] == [{id: $f, answer: "unanswered"}]' \
        "$JOBS_DIR/$id.json" >/dev/null
    [ "$(_rw_job_json "$id" '.review_wave.answer_turn.state')" = "completed" ]
    [ "$(jq -c '[.decision.options[].id]' "$JOBS_DIR/$id.json")" \
        = '["resume_with_guidance","override_open","cancel"]' ]
    [ "$(_rw_job_json "$id" '[(.attention // [])[] | .reason] | index("decision_awaiting") != null')" = "true" ]
    _rw_ev "$id" '[.[] | select(.kind == "review_wave_completed") | .detail | {cycles, status, outcome}]
        == [{cycles: 1, status: "held", outcome: "unanswered"}]'
    _rw_ev "$id" '[.[] | select(.kind == "review_answers_recorded") | .detail | {cycle, fixed, dismissed, unanswered}]
        == [{cycle: 1, fixed: 0, dismissed: 0, unanswered: 1}]'

    # The first line stands alone: it is all the origin's notice shows.
    local q first
    q=$(_rw_job_json "$id" '.question')
    first=$(printf '%s\n' "$q" | head -1)
    echo "first line: $first"
    printf '%s\n' "$first" | grep -E "^Do not merge yet: 1 blocking review findings? (has|have) no answer \($fid\)\.$" >/dev/null
    [ "${#first}" -le 160 ]
    # The per-reviewer lines and the options stay below it; no finding text anywhere.
    [[ "$q" == *"perri:correctness"* ]]
    [[ "$q" == *"mother resume $id"* ]]
    [[ "$q" == *"mother status $id"* ]]
    _rw_ev "$id" '[.[] | select(.kind == "awaiting_input") | .detail] | last
        | .paused_reason == "review_hold" and (.question | startswith("Do not merge yet: "))'
    _rw_assert_no_text "$id" "$RW_SUM_CODY" "$RW_DET_CODY" "$RW_CLAIM_MARKER"

    _ra_one_block
    local block; block=$(_ra_block)
    printf '%s\n' "$block" | grep -E '\*\*Do not merge yet: 1 blocking findings? (has|have) no answer\.\*\*' >/dev/null
    _ra_line "$block" correctness "$fid" "no answer"
    [[ "$block" == *"mother status $id"* ]]
    _ra_no_body_text "$RW_SUM_CODY" "$RW_DET_CODY"
    [[ "$block" != *"never block"* ]]
    _ra_no_draft_change

    _ra_status_section "$id" | head -1 | grep -i 'unanswered' >/dev/null
    _ra_list_line "$id" | grep -F '[REVIEW-HELD]' >/dev/null
    _rw_contract "$id"
}

@test "the hold question lists at most five unanswered ids and counts the rest, within 160 characters" {
    local id="ra-05" n arr=""
    for n in 3 8 13 18 23 28 33; do
        arr="$arr${arr:+,}$(_ra_at "$n" "SUMMARY_MANY_$n")"
    done
    _rw_lens_reply correctness "[$arr]"
    _ra_job "$id"
    _rw_run "$id"

    _ra_held "$id"
    jq -e '.review_wave.answers == {fixed: 0, dismissed: 0, unanswered: 7}' "$JOBS_DIR/$id.json" >/dev/null
    local ids first
    ids=$(jq -r '[.actionable[] | select(.severity == "blocking") | .id][0:5] | join(", ")' \
        "$MOTHER_ROOT/crew/$id/wave/c1/merged.json")
    first=$(_rw_job_json "$id" '.question' | head -1)
    echo "first line: $first (ids: $ids)"
    [[ "$first" == "Do not merge yet: 7 blocking review findings have no answer ("*"$ids"* ]]
    printf '%s\n' "$first" | grep -E 'and 2 more' >/dev/null
    _rw_assert_not grep -qE "(^|[^a-z0-9])f6([^0-9]|$)" <(printf '%s\n' "$first")
    [[ "$first" != *"SUMMARY_MANY_"* ]]
    [ "${#first}" -le 160 ]
    _rw_assert_no_text "$id" SUMMARY_MANY_ DETAIL_SUMMARY_MANY_
}

# ---------------------------------------------------------------------------
# 4. what does not count as fixed

@test "fixed is refused for the reviewed head, an older commit, a missing commit and one off the branch; an accepted commit need not be HEAD" {
    local id="ra-06" n arr=""
    for n in 3 8 13 18 23; do
        arr="$arr${arr:+,}$(_ra_at "$n" "SUMMARY_SHA_$n")"
    done
    _rw_lens_reply correctness "[$arr]"
    _ra_job "$id"
    _ra_behave 2 'reviewed=$(git rev-parse HEAD)
old=$(git rev-parse origin/main)
_commit "fix for the fifth"; good=$(git rev-parse HEAD)
_commit "later work"; _push
side=$(git commit-tree "HEAD^{tree}" -p HEAD -m "not on the branch")
_finding answer "$(_fid SUMMARY_SHA_3)" --fixed --commit "$reviewed"
_finding answer "$(_fid SUMMARY_SHA_8)" --fixed --commit "$old"
_finding answer "$(_fid SUMMARY_SHA_13)" --fixed --commit 0123456789012345678901234567890123456789
_finding answer "$(_fid SUMMARY_SHA_18)" --fixed --commit "$side"
_finding answer "$(_fid SUMMARY_SHA_23)" --fixed --commit "$good"
echo "$good" > "$ROOT/ra-good"'
    _rw_run "$id"

    cat "$MOTHER_ROOT/ra-finding.log" 2>/dev/null || true
    _ra_held "$id"
    _ra_outcome "$id" unanswered
    jq -e '.review_wave.answers == {fixed: 1, dismissed: 0, unanswered: 4}' "$JOBS_DIR/$id.json" >/dev/null
    local s f
    for s in 3 8 13 18; do
        f=$(_ra_fid "$id" "SUMMARY_SHA_$s")
        echo "SUMMARY_SHA_$s ($f) must be unanswered"
        [ "$(_rw_job_json "$id" ".review_wave.findings[] | select(.id == \"$f\") | .answer")" = "unanswered" ]
    done
    f=$(_ra_fid "$id" SUMMARY_SHA_23)
    [ "$(_rw_job_json "$id" ".review_wave.findings[] | select(.id == \"$f\") | .answer")" = "fixed" ]
    local good; good=$(cat "$MOTHER_ROOT/ra-good")
    _ra_entry "$(_ra_block)" correctness SUMMARY_SHA_23 | grep -E "fixed in \`?${good:0:7}" >/dev/null
    _ra_line "$(_ra_block)" correctness "$(_ra_fid "$id" SUMMARY_SHA_3)" "no answer"
    _ra_no_body_text SUMMARY_SHA_3 SUMMARY_SHA_8 SUMMARY_SHA_13 SUMMARY_SHA_18
}

@test "a fix that is committed but not pushed does not count on a PR job" {
    local id="ra-07"
    export MOTHER_GATES_OBSERVE_FIX=0
    _ra_blocking_job "$id"
    _ra_behave 2 "PUSH=0
fid=\$(_fid \"$RW_SUM_CODY\"); _commit 'local only'; _finding answer \"\$fid\" --fixed"
    _rw_run "$id"

    _ra_held "$id"
    [ "$(_rw_workers)" = "2" ]
    # It really was left unpushed.
    [ "$(git -C "$ORIGIN" rev-parse "refs/heads/feature/rw-$id")" != "$(_rw_head "feature/rw-$id")" ]
    _ra_outcome "$id" unanswered
    jq -e '.review_wave.answers == {fixed: 0, dismissed: 0, unanswered: 1}' "$JOBS_DIR/$id.json" >/dev/null
}

# ---------------------------------------------------------------------------
# 5. human-target findings

@test "a worker cannot dismiss a target: human finding, but fixing one is accepted" {
    local id="ra-08"
    _rw_lens_reply correctness "[$(_ra_at 3 SUMMARY_HUMAN_DISMISSED human), $(_ra_at 20 SUMMARY_HUMAN_FIXED human)]"
    _ra_job "$id"
    _ra_behave 2 'd=$(_fid SUMMARY_HUMAN_DISMISSED); x=$(_fid SUMMARY_HUMAN_FIXED)
_commit "fix the second"; _push
_finding answer "$d" --dismissed --reason "not a real problem"
_finding answer "$x" --fixed'
    _rw_run "$id"

    # Both were put to the worker.
    grep -qF SUMMARY_HUMAN_DISMISSED "$MOTHER_ROOT/stdin.2"
    grep -qF SUMMARY_HUMAN_FIXED "$MOTHER_ROOT/stdin.2"
    _ra_held "$id"
    local d x
    d=$(_ra_fid "$id" SUMMARY_HUMAN_DISMISSED)
    x=$(_ra_fid "$id" SUMMARY_HUMAN_FIXED)
    _ra_outcome "$id" unanswered
    [ "$(_rw_job_json "$id" ".review_wave.findings[] | select(.id == \"$d\") | .answer")" = "unanswered" ]
    [ "$(_rw_job_json "$id" ".review_wave.findings[] | select(.id == \"$x\") | .answer")" = "fixed" ]
    jq -e '.review_wave.answers == {fixed: 1, dismissed: 0, unanswered: 1}' "$JOBS_DIR/$id.json" >/dev/null
    _rw_job_json "$id" '.question' | head -1 | grep -F "($d)" >/dev/null
    _ra_line "$(_ra_block)" correctness "$d" "no answer"
    _ra_no_body_text SUMMARY_HUMAN_DISMISSED
}

# ---------------------------------------------------------------------------
# 6 and 7. conservative posture

@test "conservative posture: a mandatory lens that blocks holds the job with no answer turn" {
    local id="ra-09"
    _ra_conservative
    _rw_lens_reply correctness "[$(_rw_cody_finding)]"
    _ra_job "$id" "$(_ra_lenses '.scopes = {}')"
    _rw_run "$id"

    _ra_held "$id"
    _ra_no_answer_turn "$id"
    [ "$(_rw_job_json "$id" '.review_wave.answer_turn.state // "none"')" != "started" ]
    [ "$(_rw_job_json "$id" '.review_wave.answer_turn.state // "none"')" != "completed" ]
    _ra_outcome "$id" unanswered
    jq -e '.review_wave.not_run | sort_by(.lens) == [{lens: "ops-infra", reason: "posture"},
        {lens: "phi-security", reason: "posture"}, {lens: "tests", reason: "posture"}]' "$JOBS_DIR/$id.json" >/dev/null

    # Do-not-merge first, then what was not reviewed, then the findings.
    local block a b c
    block=$(_ra_block)
    a=$(printf '%s\n' "$block" | grep -n 'Do not merge yet' | head -1 | cut -d: -f1)
    b=$(printf '%s\n' "$block" | grep -ni 'reviews did not run' | head -1 | cut -d: -f1)
    c=$(printf '%s\n' "$block" | grep -nF -- "- [correctness] blocking $(_ra_fid "$id" "$RW_SUM_CODY") — no answer" | head -1 | cut -d: -f1)
    echo "lines: $a $b $c"
    [ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ]
    [ "$a" -lt "$b" ] && [ "$b" -lt "$c" ]
}

@test "conservative posture with every lens skipped succeeds, and the event, list, status and PR body all say reviews did not run" {
    local id="ra-10"
    _ra_conservative
    _ra_job "$id" "$(_ra_lenses '.default = ["correctness","tests"] | .mandatory = [] | .scopes = {}')"
    _rw_run "$id"

    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    _ra_no_answer_turn "$id"
    [ "$(_rw_rv_keys)" = "archie" ]
    _ra_outcome "$id" not_run
    jq -e '.review_wave.not_run | sort_by(.lens)
        == [{lens: "correctness", reason: "posture"}, {lens: "tests", reason: "posture"}]' "$JOBS_DIR/$id.json" >/dev/null
    _ra_succeeded "$id" '.review == "not_run" and (.reviews_not_run | sort_by(.lens))
        == [{lens: "correctness", reason: "posture"}, {lens: "tests", reason: "posture"}]'
    _rw_ev "$id" '[.[] | select(.kind == "review_answers_recorded")] | length == 0'

    _ra_list_line "$id" | grep -F '[REVIEWS-NOT-RUN]' >/dev/null
    local section; section=$(_ra_status_section "$id")
    echo "$section"
    printf '%s\n' "$section" | head -1 | grep -iE 'not[_ ]run|did not run' >/dev/null
    [[ "$section" == *"correctness"* ]]
    [[ "$section" == *"tests"* ]]

    _ra_one_block
    local line; line=$(_ra_block | grep -F '**Reviews did not run:')
    echo "$line"
    [[ "$line" == *"correctness (posture)"* ]]
    [[ "$line" == *"tests (posture)"* ]]
    _ra_no_draft_change
    _rw_contract "$id"
}

# ---------------------------------------------------------------------------
# 8. incomplete reviews

@test "lenses skipped for budget make the review incomplete and are named, without holding" {
    local id="ra-11"
    _ra_job "$id" "$(_ra_lenses '.default = ["correctness","tests","phi-security"] | .scopes = {}')" \
        observe '.review_wave = {spent_usd: 5}'
    _rw_run "$id"

    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    _ra_outcome "$id" incomplete
    jq -e '.review_wave.not_run | sort_by(.lens)
        == [{lens: "phi-security", reason: "budget"}, {lens: "tests", reason: "budget"}]' "$JOBS_DIR/$id.json" >/dev/null
    _ra_succeeded "$id" '.review == "incomplete" and (.reviews_not_run | sort_by(.lens))
        == [{lens: "phi-security", reason: "budget"}, {lens: "tests", reason: "budget"}]'
    _ra_list_line "$id" | grep -F '[REVIEWS-INCOMPLETE]' >/dev/null
    local section; section=$(_ra_status_section "$id")
    printf '%s\n' "$section" | head -1 | grep -i 'incomplete\|did not run' >/dev/null
    _ra_one_block
    local line; line=$(_ra_block | grep -F '**Some reviews did not run:')
    echo "$line"
    [[ "$line" == *"tests (budget)"* ]]
    [[ "$line" == *"phi-security (budget)"* ]]
}

@test "observe: a lens that errors is a review that did not run: no hold, no answer turn, and not called a finding" {
    local id="ra-12"
    echo 1 > "$MOTHER_ROOT/rv-exit.perri-lens.tests"
    _ra_job "$id"
    _rw_run "$id"

    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    _ra_no_answer_turn "$id"
    _ra_outcome "$id" incomplete
    jq -e '.review_wave.not_run == [{lens: "tests", reason: "error"}]' "$JOBS_DIR/$id.json" >/dev/null
    jq -e '(.review_wave.findings // []) == []' "$JOBS_DIR/$id.json" >/dev/null
    _ra_succeeded "$id" '.review == "incomplete" and .reviews_not_run == [{lens: "tests", reason: "error"}]'
    _rw_ev "$id" '[.[] | select(.kind == "review_answers_recorded" or .kind == "decision_opened")] | length == 0'
    _ra_list_line "$id" | grep -F '[REVIEWS-INCOMPLETE]' >/dev/null
    _ra_one_block
    local block; block=$(_ra_block)
    printf '%s\n' "$block" | grep -F '**Some reviews did not run:' | grep -F 'tests (error)' >/dev/null
    [[ "$block" != *"Do not merge yet"* ]]
    [[ "$block" != *"no answer"* ]]
}

@test "when no lens completes because they all errored, the review did not run" {
    local id="ra-13"
    echo 1 > "$MOTHER_ROOT/rv-exit.perri-lens.tests"
    echo 1 > "$MOTHER_ROOT/rv-exit.perri-lens.correctness"
    _ra_job "$id" "$(_ra_lenses '.default = ["correctness","tests"] | .scopes = {}')"
    _rw_run "$id"

    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    _ra_outcome "$id" not_run
    _ra_succeeded "$id" '.review == "not_run" and (.reviews_not_run | sort_by(.lens))
        == [{lens: "correctness", reason: "error"}, {lens: "tests", reason: "error"}]'
    _ra_list_line "$id" | grep -F '[REVIEWS-NOT-RUN]' >/dev/null
    _ra_block | grep -F '**Reviews did not run:' >/dev/null
}

@test "observe: a findings merge that fails leaves the review incomplete with reason merge_error" {
    local id="ra-14" real
    real=$(command -v python3)
    cat > "$_MOCK_BIN/python3" <<SHIM
#!/usr/bin/env bash
case "\$*" in *findings_merge.py\\ merge\\ *) touch "$MOTHER_ROOT/ra-merge-failed"; exit 1 ;; esac
exec "$real" "\$@"
SHIM
    chmod +x "$_MOCK_BIN/python3"
    _ra_blocking_job "$id"
    _rw_run "$id"

    [ -f "$MOTHER_ROOT/ra-merge-failed" ]
    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    _ra_no_answer_turn "$id"
    _ra_outcome "$id" incomplete
    jq -e '.review_wave.not_run | length > 0 and any(.[]; .reason == "merge_error")' "$JOBS_DIR/$id.json" >/dev/null
    _ra_succeeded "$id" '.review == "incomplete" and any(.reviews_not_run[]; .reason == "merge_error")'
    _ra_block | grep -i 'reviews did not run' >/dev/null
}

@test "answered findings with another lens that did not run are incomplete, not answered" {
    local id="ra-15"
    echo 1 > "$MOTHER_ROOT/rv-exit.perri-lens.tests"
    _ra_blocking_job "$id"
    _ra_behave 2 "$(_ra_fixes "$RW_SUM_CODY")"
    _rw_run "$id"

    _ra_answers_ok
    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    _ra_outcome "$id" incomplete
    jq -e '.review_wave.answers == {fixed: 1, dismissed: 0, unanswered: 0}' "$JOBS_DIR/$id.json" >/dev/null
    _ra_succeeded "$id" '.review == "incomplete" and .reviews_not_run == [{lens: "tests", reason: "error"}]'
    local block; block=$(_ra_block)
    printf '%s\n' "$block" | grep -F '**Some reviews did not run:' >/dev/null
    _ra_entry "$block" correctness "$RW_SUM_CODY" | grep -F 'fixed in' >/dev/null
}

# ---------------------------------------------------------------------------
# 9. nothing applicable, and nothing to answer

@test "lenses skipped for path scope or removed by the plan are not reviews that did not run: not_applicable, PR body untouched" {
    local id="ra-16"
    _ra_job "$id" "$(_ra_lenses '.default = ["ops-infra","tests"] | .mandatory = []
        | .scopes = {"ops-infra": ["infra/**"]} | .plan = {add: [], remove: ["tests"]}')"
    _rw_run "$id"

    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    [ "$(_rw_rv_keys)" = "archie" ]
    [ "$(_rw_lens "$id" ops-infra '.skip_reason')" = "path_scope" ]
    [ "$(_rw_lens "$id" tests '.skip_reason')" = "removed_by_plan" ]
    _ra_outcome "$id" not_applicable
    jq -e '(.review_wave.not_run // []) == []' "$JOBS_DIR/$id.json" >/dev/null
    _ra_succeeded "$id" '.review == "not_applicable" and (has("reviews_not_run") | not)'
    _ra_no_list_marker "$id"
    _rw_assert_not grep -qi 'did not run' <(_ra_status_section "$id")
    _ra_body_untouched
}

@test "advisory, unverified and refuted findings need no answer: the review is clean, with no answer turn and no PR edit" {
    local id="ra-17" adv refuted unverified
    adv=$(_rw_finding f1 cody advisory "app/Foo.php:3" "$RW_SUM_ADV1" "detail one" "$(_rw_good_claim)")
    refuted=$(_rw_finding f2 cody blocking "resources/js/App.vue:1" "$RW_SUM_REFUTED" "$RW_DET_REFUTED" "$(_rw_refuted_claim)")
    unverified=$(_rw_finding f3 cody blocking "app/Foo.php:37" "$RW_SUM_UNVERIFIED" "detail three" "$(_rw_unverified_claim)")
    _rw_lens_reply correctness "[$adv, $refuted, $unverified]"
    _ra_job "$id"
    _rw_run "$id"

    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    _ra_no_answer_turn "$id"
    _ra_outcome "$id" clean
    jq -e '(.review_wave.findings // []) == [] and (.review_wave.not_run // []) == []' "$JOBS_DIR/$id.json" >/dev/null
    _rw_ev "$id" '[.[] | select(.kind == "review_answers_recorded")] | length == 0'
    _ra_succeeded "$id" '.review == "clean" and (has("reviews_not_run") | not)'
    _ra_no_list_marker "$id"
    _ra_body_untouched
}

# ---------------------------------------------------------------------------
# 10. the off switch

@test "MOTHER_LENSES_OBSERVE_FIX=0: one worker run, no hold, the unanswered finding shows in the event, list and status, and no review block is written to the PR" {
    local id="ra-18"
    export MOTHER_LENSES_OBSERVE_FIX=0
    _ra_blocking_job "$id"
    _rw_run "$id"

    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    _ra_no_answer_turn "$id"
    [ "$(_rw_job_json "$id" '.review_wave.status')" = "observed" ]
    [ "$(_rw_job_json "$id" '.decision // "none"')" = "none" ]
    _ra_outcome "$id" unanswered
    jq -e '.review_wave.answers == {fixed: 0, dismissed: 0, unanswered: 1}' "$JOBS_DIR/$id.json" >/dev/null
    _rw_ev "$id" '[.[] | select(.kind == "review_answers_recorded") | .detail | {cycle, fixed, dismissed, unanswered}]
        == [{cycle: 1, fixed: 0, dismissed: 0, unanswered: 1}]'
    _ra_succeeded "$id" '.review == "unanswered"'
    _ra_list_line "$id" | grep -F '[REVIEW-UNANSWERED]' >/dev/null
    _ra_status_section "$id" | head -1 | grep -i 'unanswered' >/dev/null
    _ra_body_untouched
    _ra_no_draft_change
    _rw_assert_no_text "$id" "$RW_SUM_CODY" "$RW_DET_CODY"
}

@test "MOTHER_LENSES_OBSERVE_FIX=0 set in config.env also writes no review block in observe mode" {
    local id="ra-18b"
    echo "MOTHER_LENSES_OBSERVE_FIX=0" >> "$MOTHER_ROOT/config.env"
    _ra_blocking_job "$id"
    _rw_run "$id"

    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    _ra_no_answer_turn "$id"
    _ra_outcome "$id" unanswered
    _ra_body_untouched
}

# ---------------------------------------------------------------------------
# 11. cancel and API errors

@test "a cancel during the answer turn ends the job cancelled: no hold, no further run" {
    local id="ra-19"
    _ra_blocking_job "$id"
    _ra_behave 2 '_wait_release'
    _ra_to_answer_turn "$id"

    run mother cancel "$id"
    echo "$output"
    [ "$status" -eq 0 ]
    wait "$GL_BG_PID" || true
    GL_BG_PID=""

    [ "$(_rw_job_json "$id" '.state')" = "cancelled" ]
    [ "$(_rw_workers)" = "2" ]
    [ "$(_rw_job_json "$id" '.review_wave.status')" = "stopped" ]
    [ "$(_rw_job_json "$id" '.decision // "none"')" = "none" ]
    _rw_ev "$id" '[.[] | select(.kind == "succeeded" or .kind == "decision_opened" or .kind == "awaiting_input"
        or .kind == "review_answers_recorded")] | length == 0'
    _ra_body_untouched
}

@test "an API-error result in the answer turn takes the normal API-error failure path and is not overwritten by a hold" {
    local id="ra-20"
    _ra_blocking_job "$id"
    _ra_api_error_result
    _ra_behave 2 'OUT_FILE="$ROOT/result-429.jsonl"'
    _rw_run "$id"

    [ "$(_rw_workers)" = "2" ]
    [ "$(_rw_job_json "$id" '.state')" = "failed" ]
    [ "$(_rw_job_json "$id" '.failure_reason')" = "rate_limited" ]
    [ "$(_rw_job_json "$id" '.activity // "none"')" != "review_hold" ]
    [ "$(_rw_job_json "$id" '.paused_reason // "none"')" = "none" ]
    [ "$(_rw_job_json "$id" '.decision // "none"')" = "none" ]
    _rw_ev "$id" '[.[] | select(.kind == "succeeded" or .kind == "decision_opened" or .kind == "awaiting_input")] | length == 0'
    _rw_ev "$id" '[.[] | select(.kind == "review_rework_started") | .detail.mode] == ["resume"]'
}

@test "a run that ended in an API error gets no answer turn and no hold" {
    local id="ra-21"
    _ra_blocking_job "$id"
    _ra_api_error_result
    _ra_behave 1 'OUT_FILE="$ROOT/result-429.jsonl"'
    _rw_run "$id"

    _ra_no_answer_turn "$id"
    [ "$(_rw_job_json "$id" '.state')" = "failed" ]
    [ "$(_rw_job_json "$id" '.failure_reason')" = "rate_limited" ]
    [ "$(_rw_job_json "$id" '.decision // "none"')" = "none" ]
    _rw_ev "$id" '[.[] | select(.kind == "succeeded" or .kind == "decision_opened" or .kind == "awaiting_input")] | length == 0'
    _ra_body_untouched
}

# ---------------------------------------------------------------------------
# 12. the turn cannot start

@test "an answer turn that cannot resume the session falls back to a fresh one, which can answer" {
    local id="ra-22"
    _ra_blocking_job "$id"
    _ra_behave 2 'OUT_FILE=""; EXIT=1; PUSH=0'
    _ra_behave 3 "$(_ra_fixes "$RW_SUM_CODY")"
    _rw_run "$id"

    _ra_answers_ok
    [ "$(_rw_workers)" = "3" ]
    _rw_argv_has 3 --session-id
    _rw_assert_not _rw_argv_has 3 --resume
    grep -qF "mother finding answer" "$MOTHER_ROOT/stdin.3"
    grep -qF "$RW_SUM_CODY" "$MOTHER_ROOT/stdin.3"
    _rw_ev "$id" '[.[] | select(.kind == "review_rework_started") | .detail | [.purpose, .mode]]
        == [["answer", "resume"], ["answer", "fresh_fallback"]]'
    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    _ra_outcome "$id" answered
}

@test "when neither a resumed nor a fresh answer turn can start, it is recorded as not_started and the job is held" {
    local id="ra-23"
    _ra_blocking_job "$id"
    _ra_behave 2 'OUT_FILE=""; EXIT=1; PUSH=0'
    _ra_behave 3 'OUT_FILE=""; EXIT=1; PUSH=0'
    _rw_run "$id"

    [ "$(_rw_workers)" = "3" ]
    _ra_held "$id"
    [ "$(_rw_job_json "$id" '.review_wave.answer_turn.state')" = "not_started" ]
    _ra_outcome "$id" unanswered
    _rw_job_json "$id" '.question' | head -1 | grep -E '^Do not merge yet: ' >/dev/null
}

# ---------------------------------------------------------------------------
# 13. no_pr

@test "a no_pr job is told to commit and not push, a local commit counts as fixed, and gh is never called" {
    local id="ra-24"
    touch "$MOTHER_ROOT/rw-no-pr-url"
    _rw_lens_reply correctness "[$(_rw_cody_finding)]"
    _rw_job "$id" "$(_rw_crew "$(_ra_lenses)" observe)" '.no_pr = true'
    _ra_behave 1 'PUSH=0'
    _ra_behave 2 "PUSH=0
fid=\$(_fid \"$RW_SUM_CODY\"); _commit 'local fix'; _finding answer \"\$fid\" --fixed"
    _rw_run "$id"

    _ra_answers_ok
    [ "$(_rw_workers)" = "2" ]
    grep -qi 'commit' "$MOTHER_ROOT/stdin.2"
    grep -qF "mother finding answer" "$MOTHER_ROOT/stdin.2"
    # "do not push" is fine; any other mention of pushing is an instruction to.
    run bash -c "sed -E 's/(do not|don.t|never|no need to) push(ed)?//Ig' '$MOTHER_ROOT/stdin.2' | grep -i 'push'"
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    _ra_outcome "$id" answered
    jq -e '.review_wave.answers == {fixed: 1, dismissed: 0, unanswered: 0}' "$JOBS_DIR/$id.json" >/dev/null
    echo "gh calls: $(gh_mock_calls)"
    [ -z "$(gh_mock_calls)" ]
}

# ---------------------------------------------------------------------------
# 14. one turn per run

@test "an idle-timeout continuation gets no second answer turn" {
    local id="ra-25"
    export MOTHER_IDLE_REAP_SECONDS=5
    _ra_blocking_job "$id"
    # The answer turn goes silent until the idle watchdog reaps it.
    _ra_behave 2 'PUSH=0; OUT_FILE=""; _wait_release'
    _rw_run "$id"
    [ "$(_rw_job_json "$id" '[.state, .activity] | tostring')" = '["ready","continuation"]' ]
    [ "$(_ra_answer_turns "$id")" = "1" ]

    _rw_run "$id"
    [ "$(_rw_workers)" = "3" ]
    [ "$(_ra_answer_turns "$id")" = "1" ]
    _ra_held "$id"
    _ra_outcome "$id" unanswered
}

@test "a run started by mother resume guidance gets its own answer turn" {
    local id="ra-26"
    _ra_blocking_job "$id"
    _rw_run "$id"
    _ra_held "$id"
    [ "$(_rw_workers)" = "2" ]

    run mother resume "$id" "please answer the finding"
    echo "$output"
    [ "$status" -eq 0 ]
    _ra_behave 3 '_commit "work on the guidance"'
    _ra_behave 4 "$(_ra_fixes "$RW_SUM_CODY")"
    _rw_run "$id"

    _ra_answers_ok
    [ "$(_rw_workers)" = "4" ]
    [ "$(_ra_answer_turns "$id")" = "2" ]
    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    [ "$(_rw_job_json "$id" '.review_wave.cycle')" = "2" ]
    [ "$(_rw_job_json "$id" '.review_wave.answer_turn | [.cycle, .state] | tostring')" = '[2,"completed"]' ]
    _ra_outcome "$id" answered
    [ -f "$MOTHER_ROOT/crew/$id/answers/c2.json" ]
}

# ---------------------------------------------------------------------------
# 15. gates after the answer turn (moved / not moved HEAD: ra-01 and ra-02)

@test "enforced gates that go red on the answer turn's commit hold the job at the gates and stop the wave" {
    local id="ra-27" crew
    _rw_lens_reply correctness "[$(_rw_cody_finding)]"
    crew=$(_rw_crew "$(_ra_lenses)" enforce | jq -c '.gates.checks[0].run = "test ! -f .broken" | .gates.max_attempts = 1')
    _rw_pr "$id"
    _rw_job "$id" "$crew"
    _ra_behave 2 "fid=\$(_fid \"$RW_SUM_CODY\"); touch .broken; git add .broken; git commit -q -m 'fix, badly'; _push
_finding answer \"\$fid\" --fixed"
    _rw_run "$id"

    [ "$(_rw_workers)" = "2" ]
    [ "$(_rw_job_json "$id" '.state')" = "awaiting" ]
    [ "$(_rw_job_json "$id" '.activity')" = "gate_hold" ]
    [ "$(_rw_job_json "$id" '.decision.kind')" = "gate_hold" ]
    [ "$(_rw_job_json "$id" '.review_wave.status')" = "stopped" ]
    _rw_ev "$id" '[.[] | select(.kind == "succeeded")] | length == 0'
    [ -z "$(_rw_ready_calls)" ]
}

# ---------------------------------------------------------------------------
# 16. override_open

@test "override_open on an observe hold succeeds as overridden and the PR body still lists what is unanswered" {
    local id="ra-28"
    _rw_lens_reply correctness "[$(_ra_at 3 SUMMARY_LEFT_OPEN), $(_ra_at 20 SUMMARY_DISMISSED)]"
    _ra_job "$id"
    _ra_behave 2 "$(_ra_dismisses SUMMARY_DISMISSED "$RA_REASON")"
    _rw_run "$id"
    _ra_held "$id"

    run mother resume "$id" --option override_open
    echo "$output"
    [ "$status" -eq 0 ]

    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    [ "$(_rw_job_json "$id" '.review_wave.status')" = "overridden" ]
    _ra_succeeded "$id" '.review == "overridden" and .dismissed == 1'
    _ra_one_block
    local block; block=$(_ra_block)
    _ra_line "$block" correctness "$(_ra_fid "$id" SUMMARY_LEFT_OPEN)" "no answer"
    _ra_line "$block" correctness "$(_ra_fid "$id" SUMMARY_DISMISSED)" dismissed
    [[ "$block" == *"mother status $id"* ]]
    _ra_no_body_text SUMMARY_LEFT_OPEN SUMMARY_DISMISSED DETAIL_SUMMARY REASON_MARKER_9f3a
    _rw_assert_no_text "$id" "REASON_MARKER_9f3a" SUMMARY_LEFT_OPEN SUMMARY_DISMISSED
}

# ---------------------------------------------------------------------------
# 17. refusals

# _ra_refused <name> — that scripted call failed, and not for want of the command.
_ra_refused() {
    echo "$1: rc=$(cat "$MOTHER_ROOT/ra-try.$1.rc") $(cat "$MOTHER_ROOT/ra-try.$1")"
    [ "$(cat "$MOTHER_ROOT/ra-try.$1.rc")" != "0" ]
    _rw_assert_not grep -q 'unknown subcommand' "$MOTHER_ROOT/ra-try.$1"
}

@test "mother finding refuses an unknown id (listing the valid ones), a blank or missing reason, and records nothing" {
    local id="ra-29"
    _ra_blocking_job "$id"
    _ra_behave 2 "fid=\$(_fid \"$RW_SUM_CODY\")
_try unknown answer f99 --fixed
_try blank answer \"\$fid\" --dismissed --reason '   '
_try noreason answer \"\$fid\" --dismissed
_try nokind answer \"\$fid\"
_try list list"
    _rw_run "$id"

    [ "$(_rw_workers)" = "2" ]
    local fid; fid=$(_ra_fid "$id" "$RW_SUM_CODY")
    _ra_refused unknown
    grep -qE "(^|[^a-z0-9])$fid([^0-9]|$)" "$MOTHER_ROOT/ra-try.unknown"
    _ra_refused blank
    _ra_refused noreason
    _ra_refused nokind
    [ "$(cat "$MOTHER_ROOT/ra-try.list.rc")" = "0" ]
    grep -qF "$fid" "$MOTHER_ROOT/ra-try.list"

    local side="$MOTHER_ROOT/crew/$id/answers/c1.json"
    [ ! -f "$side" ] || jq -e '(.answers // {}) == {}' "$side" >/dev/null
    _ra_held "$id"
}

@test "mother finding answer is refused once the job is no longer running, for a job with no wave, and with no job" {
    local id="ra-30"
    _ra_blocking_job "$id"
    _rw_run "$id"
    _ra_held "$id"
    local fid; fid=$(_ra_fid "$id" "$RW_SUM_CODY")

    # A valid id on a held job: refused only because the job is not running.
    run mother finding answer "$fid" --dismissed --reason "too late" --job "$id"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" != *"unknown subcommand"* ]]
    local side="$MOTHER_ROOT/crew/$id/answers/c1.json"
    [ ! -f "$side" ] || jq -e '(.answers // {}) == {}' "$side" >/dev/null
    [ "$(_rw_job_json "$id" '.state')" = "awaiting" ]

    make_job "ra-30-nowave" "running"
    run mother finding answer f1 --fixed --job ra-30-nowave
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" != *"unknown subcommand"* ]]
    [ ! -e "$MOTHER_ROOT/crew/ra-30-nowave/answers" ]

    run mother finding answer f1 --fixed
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" != *"unknown subcommand"* ]]
}

# ---------------------------------------------------------------------------
# 18. enforce

@test "enforce: the rework turn says how to answer, the answer is recorded, and the cycle, draft and ready behaviour are unchanged" {
    local id="ra-31"
    _rw_lens_reply correctness "[$(_rw_cody_finding)]"
    _rw_lens_reply correctness '[]' 2
    _ra_job "$id" "$RW_LENSES" enforce
    _ra_behave 2 "$(_ra_fixes "$RW_SUM_CODY")"
    _rw_run "$id"

    grep -qF "mother finding answer" "$MOTHER_ROOT/stdin.2"
    _ra_answers_ok
    jq -e '[.answers[]] | length == 1 and .[0].answer == "fixed"' "$MOTHER_ROOT/crew/$id/answers/c1.json" >/dev/null
    _rw_ev "$id" '[.[] | select(.kind == "review_answers_recorded") | .detail | {cycle, fixed, dismissed, unanswered}]
        == [{cycle: 1, fixed: 1, dismissed: 0, unanswered: 0}]'

    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    [ "$(_rw_workers)" = "2" ]
    [ "$(_ra_answer_turns "$id")" = "0" ]
    [ "$(_rw_job_json "$id" '.review_wave.status')" = "shipped" ]
    _rw_ev "$id" '[.[] | select(.kind == "review_cycle_completed") | .detail | {cycle, decision}]
        == [{cycle: 1, decision: "continue"}, {cycle: 2, decision: "ship"}]'
    [ "$(_rw_ready_calls | wc -l | tr -d ' ')" = "1" ]
    [ -z "$(grep -v ' true$' "$MOTHER_ROOT/rv-log")" ]
    local outcome; outcome=$(_rw_job_json "$id" '.review_wave.outcome')
    echo "outcome=$outcome"
    [ "$outcome" = "clean" ] || [ "$outcome" = "answered" ]
    _ra_succeeded "$id" ".review == \"$outcome\""
    _rw_assert_no_text "$id" "$RW_SUM_CODY" "$RW_DET_CODY"
    _rw_contract "$id"
}

@test "enforce: a dismissal does not stop the next review; the cycle cap still holds the draft PR, with the review block written" {
    local id="ra-32"
    _rw_lens_reply correctness "[$(_rw_cody_finding)]"
    _ra_job "$id" "$RW_LENSES" enforce
    _ra_behave 2 "$(_ra_dismisses "$RW_SUM_CODY" "$RA_REASON")"
    _rw_run "$id"

    _ra_answers_ok
    _ra_held "$id"
    [ "$(_rw_workers)" = "2" ]
    [ "$(_rw_job_json "$id" '.review_wave.cycle')" = "2" ]
    _rw_ev "$id" '[.[] | select(.kind == "review_cycle_started")] | length == 2'
    _rw_ev "$id" '[.[] | select(.kind == "review_answers_recorded" and .detail.cycle == 1) | .detail.dismissed] == [1]'
    [ -z "$(_rw_ready_calls)" ]
    [ "$(gh_mock_pr_draft "$RW_PR")" = "true" ]
    _ra_outcome "$id" unanswered
    _ra_one_block
    local block; block=$(_ra_block)
    _ra_line "$block" correctness "$(_ra_fid "$id" "$RW_SUM_CODY" 2)" "no answer"
    _ra_line "$block" correctness "$(_ra_fid "$id" "$RW_SUM_CODY" 1)" "cycle 1: dismissed"
    _ra_no_body_text "$RW_SUM_CODY" "$RW_DET_CODY" REASON_MARKER_9f3a
    _rw_assert_no_text "$id" "REASON_MARKER_9f3a" "$RW_SUM_CODY" "$RW_DET_CODY"
}

# ---------------------------------------------------------------------------
# 19. someone else takes the job during the turn

# _ra_wrote_nothing <id> — this supervisor recorded and presented nothing more.
_ra_wrote_nothing() {
    [ "$(_rw_job_json "$1" '.decision // "none"')" = "none" ]
    [ "$(_rw_job_json "$1" '.review_wave.outcome // "none"')" = "none" ]
    _rw_ev "$1" '[.[] | select(.kind == "review_answers_recorded" or .kind == "review_wave_completed"
        or .kind == "decision_opened" or .kind == "succeeded" or .kind == "failed")] | length == 0'
    _ra_body_untouched
    _ra_no_draft_change
}

@test "a newer supervisor taking over during the answer turn: this one records nothing and holds nothing" {
    local id="ra-33"
    _ra_blocking_job "$id"
    _ra_behave 2 '_wait_release'
    _ra_to_answer_turn "$id"
    # Another supervisor owns the job now (a pid that is nobody's).
    _ra_edit_job "$id" '.worker_pid = 999999999'
    _rw_finish

    [ "$(_rw_job_json "$id" '.state')" = "running" ]
    [ "$(_rw_job_json "$id" '.worker_pid')" = "999999999" ]
    [ "$(_rw_job_json "$id" '.activity')" = "review_rework" ]
    _rw_ev "$id" '[.[] | select(.kind == "awaiting_input")] | length == 0'
    _ra_wrote_nothing "$id"
}

@test "a quota pause during the answer turn keeps the job paused for quota, not held for review" {
    local id="ra-34"
    _ra_blocking_job "$id"
    _ra_behave 2 'PUSH=0; _wait_release'
    _ra_to_answer_turn "$id"
    _ra_edit_job "$id" '.pause_requested = true | .paused_reason = "quota_5h" | .auto_resume_at = 4102444800'
    wait "$GL_BG_PID" || true
    GL_BG_PID=""

    [ "$(_rw_job_json "$id" '.state')" = "awaiting" ]
    [ "$(_rw_job_json "$id" '.paused_reason')" = "quota_5h" ]
    [ "$(_rw_job_json "$id" '.activity // "none"')" != "review_hold" ]
    [ "$(_rw_job_json "$id" '.review_wave.status')" = "stopped" ]
    _ra_wrote_nothing "$id"
}

@test "a worker question (mother await) during the answer turn is not overwritten by a review hold" {
    local id="ra-35"
    _ra_blocking_job "$id"
    _ra_behave 2 'mother await --question "QUESTION_MARK which way?" >>"$ROOT/ra-finding.log" 2>&1'
    _rw_run "$id"

    [ "$(_rw_workers)" = "2" ]
    [ "$(_rw_job_json "$id" '.state')" = "awaiting" ]
    [ "$(_rw_job_json "$id" '.paused_reason')" = "user" ]
    [[ "$(_rw_job_json "$id" '.question')" == *"QUESTION_MARK"* ]]
    [ "$(_rw_job_json "$id" '.activity // "none"')" != "review_hold" ]
    [ "$(_rw_job_json "$id" '.review_wave.status')" = "stopped" ]
    _ra_wrote_nothing "$id"
}

# ---------------------------------------------------------------------------
# the succeeded event, everywhere it is written; failed PR writes

@test "with lenses configured but no wave run the succeeded event says not_run; a job without lenses gets no review key" {
    export MOTHER_LENSES_ENABLED=0
    _ra_job "ra-36"
    _rw_run "ra-36"
    _ra_succeeded "ra-36" '.review == "not_run" and .reviews_not_run == []'
    [ "$(_rw_job_json ra-36 'has("review_wave")')" = "false" ]

    unset MOTHER_LENSES_ENABLED
    _rw_pr "ra-36b"
    _rw_job "ra-36b" "$(_rw_crew null)"
    _rw_run "ra-36b"
    _ra_succeeded "ra-36b" '(has("review") | not) and (has("reviews_not_run") | not)'
}

@test "a worker reaped after its final result also reports the review outcome on the succeeded event" {
    local id="ra-37"
    export MOTHER_RESULT_GRACE_SECONDS=3
    _ra_job "$id"
    _ra_behave 1 'POST=_wait_release'
    _rw_run "$id"
    _ra_succeeded "$id" '(.reaped | length) > 0 and .review == "clean"'
}

@test "a PR body write that fails does not change the job's state" {
    local id="ra-38"
    mv "$_MOCK_BIN/gh" "$_MOCK_BIN/gh.real"
    cat > "$_MOCK_BIN/gh" <<'SHIM'
#!/usr/bin/env bash
if [ "${1:-} ${2:-}" = "pr edit" ]; then
    printf '%s\n' "$*" >> "${MOTHER_ROOT:-$MOTHER_LIVE_ROOT}/mock-gh-calls"
    exit 1
fi
exec "$(dirname "$0")/gh.real" "$@"
SHIM
    chmod +x "$_MOCK_BIN/gh"
    _ra_blocking_job "$id"
    _rw_run "$id"

    [ -n "$(_rw_edit_calls)" ]
    _ra_held "$id"
    _ra_outcome "$id" unanswered
}

# ---------------------------------------------------------------------------
# 20. releasing a review hold with guidance, with nothing new to commit

# _ra_guided <id> — a job already held for review, now released with guidance.
_ra_guided() {
    _ra_held "$1"
    run mother resume "$1" "that finding does not apply here; say so"
    echo "$output"
    [ "$status" -eq 0 ]
}

# _ra_released_ok <id> <head-before> — the guidance run ended succeeded on the
# unchanged, pushed head.
_ra_released_ok() {
    echo "failure_reason=$(_rw_job_json "$1" '.failure_reason')"
    [ "$(_rw_job_json "$1" '.state')" = "succeeded" ]
    [ "$(_rw_head "feature/rw-$1")" = "$2" ]
    [ "$(git -C "$ORIGIN" rev-parse "refs/heads/feature/rw-$1")" = "$2" ]
    _rw_ev "$1" '[.[] | select(.kind == "failed")] | length == 0'
}

@test "observe: guidance that needs no new commit ends succeeded when the new wave's finding is dismissed" {
    local id="ra-39"
    _ra_blocking_job "$id"
    _rw_run "$id"
    local head; head=$(_rw_head "feature/rw-$id")
    _ra_guided "$id"
    _ra_behave 4 "$(_ra_dismisses "$RW_SUM_CODY" "$RA_REASON")"
    _rw_run "$id"

    _ra_answers_ok
    [ "$(_rw_workers)" = "4" ]
    _ra_released_ok "$id" "$head"
    _ra_outcome "$id" answered
}

@test "observe: guidance that needs no new commit ends succeeded when the new wave is clean" {
    local id="ra-40"
    _ra_blocking_job "$id"
    _rw_lens_reply correctness '[]' 2
    _rw_run "$id"
    local head; head=$(_rw_head "feature/rw-$id")
    _ra_guided "$id"
    _rw_run "$id"

    [ "$(_rw_workers)" = "3" ]
    _ra_released_ok "$id" "$head"
    _ra_outcome "$id" clean
}

@test "enforced lenses: guidance that needs no new commit ends succeeded when the new wave is clean, and the PR is marked ready" {
    local id="ra-41"
    _rw_lens_reply correctness "[$(_rw_human_finding)]"
    _rw_lens_reply correctness '[]' 2
    _ra_job "$id" "$RW_LENSES" observe
    _rw_run "$id"
    local head; head=$(_rw_head "feature/rw-$id")
    _ra_guided "$id"
    _rw_run "$id"

    _ra_released_ok "$id" "$head"
    _ra_outcome "$id" clean
    [ "$(gh_mock_pr_draft "$RW_PR")" = "false" ]
}

@test "guidance run that commits but does not push still fails, even with a clean wave" {
    local id="ra-42"
    # Otherwise the built-in `pushed` gate's fix turn would push the commit.
    export MOTHER_GATES_OBSERVE_FIX=0
    _ra_blocking_job "$id"
    _rw_lens_reply correctness '[]' 2
    _rw_run "$id"
    _ra_guided "$id"
    _ra_behave 3 'PUSH=0; _commit "local only"'
    _rw_run "$id"

    [ "$(_rw_job_json "$id" '.state')" = "failed" ]
    [ "$(_rw_job_json "$id" '.failure_reason')" = "rework_no_new_commit" ]
}

@test "guidance run with no new commit still fails when the new wave's reviews did not all run" {
    local id="ra-43"
    _ra_blocking_job "$id"
    _rw_lens_reply correctness '[]' 2
    _rw_run "$id"
    _ra_guided "$id"
    echo 1 > "$MOTHER_ROOT/rv-exit.perri-lens.tests"
    _rw_run "$id"

    [ "$(_rw_job_json "$id" '.review_wave.outcome')" = "incomplete" ]
    [ "$(_rw_job_json "$id" '.state')" = "failed" ]
    [ "$(_rw_job_json "$id" '.failure_reason')" = "rework_no_new_commit" ]
}

# ---------------------------------------------------------------------------
# 21. limiter release during the answer turn

@test "a run released from a limiter hold mid answer turn replays the turn, and the next wave cycle gets its own answer turn" {
    local id="ra-44"
    _ra_blocking_job "$id"
    _ra_behave 2 'PUSH=0; _wait_release'
    _ra_to_answer_turn "$id"
    _ra_edit_job "$id" '.pause_requested = true | .paused_reason = "limiter_hold"'
    wait "$GL_BG_PID" || true
    GL_BG_PID=""
    [ "$(_rw_job_json "$id" '.state')" = "awaiting" ]
    [ "$(_rw_job_json "$id" '.paused_reason')" = "limiter_hold" ]

    # What mother-runner's _resume_limiter_hold writes.
    _ra_edit_job "$id" '.state = "ready"
        | .pending_answer = "The limiter released this job — continue from where you left off."
        | .resume_session_id = .session_id | .resume_kind = "limiter_hold"
        | .resume_count = ((.resume_count // 0) + 1)
        | .paused_reason = null | .pause_requested = null | .limiter_hold = null'
    _ra_behave 3 "$(_ra_dismisses "$RW_SUM_CODY" "$RA_REASON")"
    _ra_behave 4 "$(_ra_dismisses "$RW_SUM_CODY" "$RA_REASON")"
    _rw_run "$id"

    _ra_answers_ok
    echo "failure_reason=$(_rw_job_json "$id" '.failure_reason') workers=$(_rw_workers)"
    [ "$(_rw_workers)" = "4" ]
    [ "$(_ra_answer_turns "$id")" = "2" ]
    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    [ "$(_rw_job_json "$id" '.review_wave.cycle')" = "2" ]
    [ "$(_rw_job_json "$id" '.review_wave.answer_turn | [.cycle, .state] | tostring')" = '[2,"completed"]' ]
    _ra_outcome "$id" answered
}

# ---------------------------------------------------------------------------
# 22. what the PR body may carry

@test "@ mentions in finding text are stripped from the PR review block" {
    local id="ra-45" fixed_f adv_f
    fixed_f=$(_ra_at 3 "ping @octocat about this")
    adv_f=$(_rw_finding f2 redd advisory "app/Foo.php:20" "ask @hubber too" "detail")
    _rw_lens_reply correctness "[$fixed_f, $adv_f]"
    _ra_job "$id"
    _ra_behave 2 "$(_ra_fixes "ping @octocat about this")"
    _rw_run "$id"

    _ra_answers_ok
    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    local block; block=$(_ra_block)
    printf '%s\n' "$block"
    [[ "$block" == *"- [correctness] ping octocat about this — fixed in "* ]]
    [[ "$block" == *"ask hubber too"* ]]
    _rw_assert_not grep -qE '@[A-Za-z0-9]' <(printf '%s\n' "$block")
}

@test "override_open lists an open finding that takes no answer as lens, severity, id and open" {
    local id="ra-46"
    echo 1 > "$MOTHER_ROOT/rv-exit.perri-lens.tests"
    _ra_job "$id" "$RW_LENSES" enforce
    _rw_run "$id"
    _ra_held "$id"

    run mother resume "$id" --option override_open
    echo "$output"
    [ "$status" -eq 0 ]

    local fid block
    fid=$(jq -r '[.actionable[] | select(.kind == "lens_error")][0].id' "$MOTHER_ROOT/crew/$id/wave/c1/merged.json")
    block=$(_ra_block)
    printf '%s\n' "$block"
    printf '%s\n' "$block" | grep -E -- "^- \[[^]]+\] blocking $fid — open\$" >/dev/null
    [[ "$block" == *"mother status $id"* ]]
}

# ---------------------------------------------------------------------------
# 23. who may answer, and what may be dismissed

# _ra_running_wave <id> — a running job with one answerable finding, f1.
_ra_running_wave() {
    make_job "$1" "running" '.review_wave = {cycle: 1} | .repo_path = "'"$REPO"'"'
    mkdir -p "$MOTHER_ROOT/crew/$1/wave/c1"
    jq -n '{actionable: [{id: "f1", severity: "blocking", target: "cody", lenses: ["correctness"], summary: "s"}]}' \
        > "$MOTHER_ROOT/crew/$1/wave/c1/merged.json"
}

@test "a worker cannot answer another job's finding with --job; the operator and the job's own worker can" {
    _ra_running_wave "ra-47-other"

    MOTHER_JOB_ID="ra-47-mine" run mother finding answer f1 --dismissed --reason "x" --job ra-47-other
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e "$MOTHER_ROOT/crew/ra-47-other/answers" ]

    MOTHER_JOB_ID="ra-47-other" run mother finding answer f1 --dismissed --reason "x" --job ra-47-other
    echo "$output"
    [ "$status" -eq 0 ]

    run mother finding answer f1 --dismissed --reason "y" --job ra-47-other
    echo "$output"
    [ "$status" -eq 0 ]
}

# _ra_phi_job <id> — correctness and phi-security raise the same blocking finding.
_ra_phi_job() {
    _rw_lens_reply correctness "[$(_rw_cody_finding)]"
    _rw_lens_reply phi-security "[$(_rw_cody_finding)]"
    _ra_job "$1"
}

@test "a finding raised by phi-security cannot be dismissed, and the refusal says so" {
    local id="ra-48"
    _ra_phi_job "$id"
    _ra_behave 2 "_try phi answer \"\$(_fid \"$RW_SUM_CODY\")\" --dismissed --reason 'not PHI'"
    _rw_run "$id"

    jq -e --arg s "$RW_SUM_CODY" '.actionable[] | select(.summary == $s) | .lenses | index("phi-security") != null' \
        "$MOTHER_ROOT/crew/$id/wave/c1/merged.json" >/dev/null
    _ra_refused phi
    grep -qF 'phi-security' "$MOTHER_ROOT/ra-try.phi"
    local side="$MOTHER_ROOT/crew/$id/answers/c1.json"
    [ ! -f "$side" ] || jq -e '(.answers // {}) == {}' "$side" >/dev/null
    _ra_held "$id"
}

@test "a finding raised by phi-security can be fixed" {
    local id="ra-49"
    _ra_phi_job "$id"
    _ra_behave 2 "$(_ra_fixes "$RW_SUM_CODY")"
    _rw_run "$id"

    _ra_answers_ok
    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
    _ra_outcome "$id" answered
}

@test "a phi-security dismissal written straight into the answers file counts as unanswered" {
    local id="ra-50"
    _ra_phi_job "$id"
    _ra_behave 2 "fid=\$(_fid \"$RW_SUM_CODY\")
mkdir -p \"\$ROOT/crew/\$MOTHER_JOB_ID/answers\"
jq -n --arg f \"\$fid\" '{cycle: 1, answers: {(\$f): {answer: \"dismissed\", reason: \"forged\", commit: null, at: \"2027-01-01T00:00:00Z\"}}}' \\
    > \"\$ROOT/crew/\$MOTHER_JOB_ID/answers/c1.json\""
    _rw_run "$id"

    jq -e '[.answers[]][0].reason == "forged"' "$MOTHER_ROOT/crew/$id/answers/c1.json" >/dev/null
    _ra_held "$id"
    _ra_outcome "$id" unanswered
    jq -e '.review_wave.answers == {fixed: 0, dismissed: 0, unanswered: 1}' "$JOBS_DIR/$id.json" >/dev/null
}

# ---------------------------------------------------------------------------
# 24. dismissals are counted where the job is reported

@test "a job that succeeds with dismissed findings says how many in the succeeded event, list and status" {
    local id="ra-51"
    _rw_lens_reply correctness "[$(_ra_at 3 SUMMARY_D1), $(_ra_at 20 SUMMARY_D2)]"
    _ra_job "$id"
    _ra_behave 2 "$(_ra_dismisses SUMMARY_D1 one)
$(_ra_dismisses SUMMARY_D2 two)"
    _rw_run "$id"

    _ra_answers_ok
    _ra_succeeded "$id" '.review == "answered" and .dismissed == 2'
    _ra_list_line "$id" | grep -F '[DISMISSED:2]' >/dev/null
    local section; section=$(_ra_status_section "$id")
    echo "$section"
    printf '%s\n' "$section" | grep -E 'Dismissed: +2([^0-9]|$)' >/dev/null
}

@test "a job that succeeds with nothing dismissed carries no dismissed count or marker" {
    local id="ra-52"
    _ra_job "$id"
    _rw_run "$id"

    _ra_succeeded "$id" '.review == "clean" and (has("dismissed") | not)'
    _rw_assert_not grep -qF '[DISMISSED' <(_ra_list_line "$id")
}

# ---------------------------------------------------------------------------
# 25. limits on the no-commit release, and on earlier-cycle text

# _ra_park_mid_turn <id> / _ra_release <id> [extra-jq] — a limiter park inside
# the answer turn, then what mother-runner's _resume_limiter_hold writes.
_ra_park_mid_turn() {
    _ra_behave "${2:-2}" 'PUSH=0; _wait_release'
    _ra_to_answer_turn "$1" "${2:-2}"
    _ra_edit_job "$1" '.pause_requested = true | .paused_reason = "limiter_hold"'
    wait "$GL_BG_PID" || true
    GL_BG_PID=""
    [ "$(_rw_job_json "$1" '.state')" = "awaiting" ]
}
_ra_release() {
    _ra_edit_job "$1" ".state = \"ready\"
        | .pending_answer = \"The limiter released this job — continue from where you left off.\"
        | .resume_session_id = .session_id | .resume_kind = \"limiter_hold\"
        | .resume_count = ((.resume_count // 0) + 1)
        | .paused_reason = null | .pause_requested = null | .limiter_hold = null ${2:-}"
}

@test "a finding reported fixed in an earlier cycle and raised again shows no text in the PR body" {
    local id="ra-53"
    _rw_lens_reply correctness "[$(_rw_cody_finding)]"
    _ra_job "$id" "$RW_LENSES" enforce
    _ra_behave 2 "$(_ra_fixes "$RW_SUM_CODY")"
    _rw_run "$id"

    _ra_held "$id"
    local block; block=$(_ra_block)
    [[ "$block" == *"cycle 1: reported fixed in "* ]]
    [[ "$block" != *"$RW_SUM_CODY"* ]]
}

@test "a released idle-timeout continuation also gets another answer turn" {
    local id="ra-54"
    _ra_blocking_job "$id"
    _ra_park_mid_turn "$id"
    _ra_release "$id" '| .activity = "continuation"'
    _ra_behave 3 "$(_ra_dismisses "$RW_SUM_CODY" "$RA_REASON")"
    _ra_behave 4 "$(_ra_dismisses "$RW_SUM_CODY" "$RA_REASON")"
    _rw_run "$id"

    [ "$(_ra_answer_turns "$id")" = "2" ]
    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]
}

@test "a run after a review hold that was not started by guidance still has to push a commit" {
    local id="ra-55"
    _ra_blocking_job "$id"
    _rw_lens_reply correctness '[]' 2
    _rw_run "$id"
    _ra_held "$id"
    _ra_edit_job "$id" '.state = "ready" | .activity = null | .paused_reason = null | .question = null'
    _rw_run "$id"

    [ "$(_rw_job_json "$id" '.state')" = "failed" ]
    [ "$(_rw_job_json "$id" '.failure_reason')" = "rework_no_new_commit" ]
}

@test "guidance run that leaves its edit uncommitted still fails, even with a clean wave" {
    local id="ra-56"
    export MOTHER_GATES_OBSERVE_FIX=0
    _ra_blocking_job "$id"
    _rw_lens_reply correctness '[]' 2
    _rw_run "$id"
    _ra_guided "$id"
    _ra_behave 3 'PUSH=0; echo "// not committed" >> app/Foo.php'
    _rw_run "$id"

    [ "$(_rw_job_json "$id" '.state')" = "failed" ]
    [ "$(_rw_job_json "$id" '.failure_reason')" = "rework_no_new_commit" ]
}

@test "a release does not excuse a parked run that had not pushed the commit it owed" {
    local id="ra-57"
    export MOTHER_GATES_OBSERVE_FIX=0
    _ra_blocking_job "$id"
    # Clean on the first run; the finding appears from the second on (a
    # scripted reply stays in place until a later one replaces it).
    _rw_lens_reply correctness '[]' 1
    _rw_lens_reply correctness "[$(_rw_cody_finding)]" 2
    _rw_run "$id"
    [ "$(_rw_job_json "$id" '.state')" = "succeeded" ]

    # A rework run: it starts with the PR up, and commits nothing.
    _ra_edit_job "$id" '.state = "ready" | .activity = "cody_rework"'
    _ra_park_mid_turn "$id" 3
    _ra_release "$id"
    _ra_behave 4 "$(_ra_dismisses "$RW_SUM_CODY" "$RA_REASON")"
    _ra_behave 5 "$(_ra_dismisses "$RW_SUM_CODY" "$RA_REASON")"
    _rw_run "$id"

    [ "$(_rw_job_json "$id" '.state')" = "failed" ]
    [ "$(_rw_job_json "$id" '.failure_reason')" = "rework_no_new_commit" ]
}
