#!/usr/bin/env bash
# review_wave_helper.bash — the `_rw_*` harness for the review wave inside a real
# `mother-run-job` (moved out of review_wave.bats so review_answers.bats can use
# it too). Load after test_helper and gh_mock:
#   load 'test_helper'
#   load 'gh_mock'
#   load 'review_wave_helper'
# and call _rw_setup / _rw_teardown from setup() / teardown(). The stand-in's
# files are documented at the top of review_wave.bats.

RW_PR="https://github.com/Carefeed/test/pull/42"

# Distinctive texts. Finding text, claim quotes and adherence notes must reach
# the PR/worker/side files only — never the job JSON or the event log (HC14-8).
RW_SUM_CODY="SUMMARY_MARKER_cody_a1b2"
RW_DET_CODY="DETAIL_MARKER_cody_a1b2"
RW_SUM_HUMAN="SUMMARY_MARKER_human_c3d4"
RW_DET_HUMAN="DETAIL_MARKER_human_c3d4"
RW_SUM_REFUTED="SUMMARY_MARKER_refuted_e5f6"
RW_DET_REFUTED="DETAIL_MARKER_refuted_e5f6"
RW_SUM_ADV1="SUMMARY_MARKER_advisory_one"
RW_SUM_ADV2="SUMMARY_MARKER_advisory_two"
RW_SUM_UNVERIFIED="SUMMARY_MARKER_unverified_77"
RW_NOTES="ADHERENCE_NOTES_MARKER_5c2e"
# Lives in app/Foo.php line 3, so it is a claim quote that really is in the file.
RW_CLAIM_MARKER="CLAIM_MARKER_77e1"
RW_QUOTE='if ($isApache) { // CLAIM_MARKER_77e1'
# Lives far (> 15 lines) from line 3: a quote found only elsewhere is `unverified`.
RW_FAR_QUOTE='$far = 2; // FAR_MARKER_c3d9'
RW_ABSENT_QUOTE="QUOTE_ABSENT_zz9"

RW_EXAMINED='["app/Foo.php","resources/js/App.vue"]'
RW_LENSES='{"mode":"enforce","default":["correctness","tests","phi-security","ops-infra"],"mandatory":["correctness"],"scopes":{"ops-infra":["infra/**",".github/**"]},"budget_usd":3,"cycle_cap":2}'

# The worker's rework "fix": touch an already-changed file (so every changed
# file stays covered by the clean reviewers' examined lists) and commit.
RW_FIX_SNIPPET='echo "// reworked" >> app/Foo.php; git add app/Foo.php; git commit -q -m "address review"'

_rw_setup() {
    setup_mother_env
    unset MOTHER_GATES_ENABLED MOTHER_LENSES_ENABLED MOTHER_PHI_REPOS MOTHER_JOB_ID GH_MOCK_FAIL_DRAFT
    export MOTHER_POSTURE_ENABLED=0
    export MOTHER_IDLE_REAP_SECONDS=120
    export MOTHER_RESULT_GRACE_SECONDS=120
    GL_BG_PID=""

    gh_mock_install
    mkdir -p "$MOTHER_ROOT/rv" "$MOTHER_ROOT/rv-script"
    _rw_install_claude
    _rw_clean_all

    ORIGIN="$MOTHER_ROOT/origin.git"
    REPO="$MOTHER_ROOT/work/rwrepo"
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

_rw_teardown() {
    # Release anything blocked on $MOTHER_ROOT/release, and reap a supervisor a
    # failed assertion left behind (only the pid this test started).
    touch "$MOTHER_ROOT/release" 2>/dev/null || true
    if [ -n "${GL_BG_PID:-}" ]; then
        kill "$GL_BG_PID" 2>/dev/null || true
    fi
    teardown_mother_env
}

# ---------------------------------------------------------------------------
# Harness: the claude stand-in

_rw_install_claude() {
    {
        printf '#!/usr/bin/env bash\nMOCK_CLAUDE_BIN=%q\nPR_KEY=%q\n' \
            "$_HELPER_DIR/mock_claude" "$(printf '%s' "$RW_PR" | tr -c 'a-zA-Z0-9' '_')"
        cat <<'CLAUDE'
ROOT="${MOTHER_LIVE_ROOT:-${MOTHER_ROOT:-}}"
_now_ms() { python3 -c 'import time; print(int(time.time() * 1000))'; }
_draft() { jq -r '.isDraft' "$ROOT/gh/pr/$PR_KEY.json" 2>/dev/null || echo unknown; }

agent=""; prev=""
for a in "$@"; do
    if [ "$prev" = "--agent" ]; then agent="$a"; break; fi
    prev="$a"
done

case "$agent" in
archie|perri-lens)
    # ---- a reviewer ----
    lens="${MOTHER_REVIEW_LENS:-}"
    [ "$agent" = "archie" ] && lens=""
    key="$agent${lens:+.$lens}"
    k=$(( $(cat "$ROOT/rv-seq.$key" 2>/dev/null || echo 0) + 1 ))
    echo "$k" > "$ROOT/rv-seq.$key"
    printf '%s\n' "$@" > "$ROOT/rv-argv.$key.$k"
    if [ -f "$ROOT/rv-script/$key.$k" ]; then cp "$ROOT/rv-script/$key.$k" "$ROOT/rv/$key.jsonl"; fi
    start=$(_now_ms)
    draft=$(_draft)
    sleep_s=$(cat "$ROOT/rv-sleep.$key" 2>/dev/null || cat "$ROOT/rv-sleep" 2>/dev/null || echo 0)
    exit_c=$(cat "$ROOT/rv-exit.$key" 2>/dev/null || echo 0)
    while [ -f "$ROOT/rv-block" ] && [ ! -f "$ROOT/release" ]; do sleep 0.2; done
    MOCK_CLAUDE_STDOUT_BY_AGENT_DIR="$ROOT/rv" \
        MOCK_CLAUDE_ARGS_FILE="$ROOT/rv-mockargs.$key.$k" \
        MOCK_CLAUDE_STDIN_FILE="$ROOT/rv-stdin.$key.$k" \
        MOCK_CLAUDE_SLEEP="$sleep_s" MOCK_CLAUDE_EXIT="$exit_c" \
        "$MOCK_CLAUDE_BIN" "$@"
    rc=$?
    end=$(_now_ms)
    echo "$key $k $start $end $draft" >> "$ROOT/rv-log"
    exit "$rc"
    ;;
esac

# ---- the worker ----
n=$(( $(cat "$ROOT/ge-count" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$ROOT/ge-count"
printf '%s\n' "$@" > "$ROOT/argv.$n"
cat > "$ROOT/stdin.$n"
_draft > "$ROOT/wk-draft.$n"
PUSH=1; EXIT=0; SLEEP=0; POST=""; OUT_FILE="default"
BR=$(git rev-parse --abbrev-ref HEAD 2>/dev/null)
if [ -f "$ROOT/ge-behave.$n" ]; then . "$ROOT/ge-behave.$n"; fi
if [ "$PUSH" = "1" ]; then
    git push -q origin "HEAD:refs/heads/$BR" >/dev/null 2>&1 || true
fi
if [ "$n" = "1" ] && [ ! -f "$ROOT/rw-no-pr-url" ]; then
    echo "opened https://github.com/Carefeed/test/pull/42"
fi
if [ "$OUT_FILE" = "default" ]; then
    cat <<'EOF'
{"type":"assistant","message":{"id":"msg_rw","model":"claude-sonnet-5","parent_tool_use_id":null,"usage":{"input_tokens":10,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":5}}}
{"type":"result","subtype":"success","is_error":false,"total_cost_usd":0.01,"modelUsage":{}}
EOF
elif [ -n "$OUT_FILE" ]; then
    cat "$OUT_FILE"
fi
[ "$SLEEP" = "0" ] || sleep "$SLEEP"
[ -z "$POST" ] || eval "$POST"
exit "$EXIT"
CLAUDE
    } > "$_MOCK_BIN/claude"
    chmod +x "$_MOCK_BIN/claude"
}

# _rw_behave <n> <shell-snippet> — script WORKER invocation <n> (sourced inside the
# stand-in, cwd = the job's work dir; may set PUSH, EXIT, SLEEP, POST, OUT_FILE).
_rw_behave() { printf '%s\n' "$2" > "$MOTHER_ROOT/ge-behave.$1"; }

# ---------------------------------------------------------------------------
# Harness: canned reviewer replies (stream-json, the way real claude prints them)

# _rw_emit <result-text> — a stream-json reply whose .result is the text.
_rw_emit() {
    jq -nc '{type: "assistant", message: {id: "msg_rv", model: "claude-sonnet-5", parent_tool_use_id: null,
             usage: {input_tokens: 1000, cache_creation_input_tokens: 0, cache_read_input_tokens: 0, output_tokens: 150}}}'
    jq -nc --arg r "$1" '{type: "result", subtype: "success", is_error: false, total_cost_usd: 0.02, result: $r}'
}

# _rw_dest <key> [k] — where <key>'s reply for invocation k (default: every one) goes.
_rw_dest() {
    if [ -n "${2:-}" ]; then printf '%s' "$MOTHER_ROOT/rv-script/$1.$2"; else printf '%s' "$MOTHER_ROOT/rv/$1.jsonl"; fi
}

# _rw_lens_reply <lens> <findings-json> [k] [examined-json]
_rw_lens_reply() {
    local text
    text=$(printf 'Reviewed the patch.\n\n```findings\n%s\n```\n\n```examined\n%s\n```' "$2" "${4:-$RW_EXAMINED}")
    _rw_emit "$text" > "$(_rw_dest "perri-lens.$1" "${3:-}")"
}

# _rw_adh_reply <pass|fail> [notes] [k]
_rw_adh_reply() {
    _rw_emit "$(printf 'ADHERENCE: %s\nNOTES:\n%s' "$1" "${2:-$RW_NOTES}")" > "$(_rw_dest archie "${3:-}")"
}

# Everyone clean: adherence passes, every lens reports nothing and examined everything.
_rw_clean_all() {
    local l
    _rw_adh_reply pass
    for l in correctness phi-security tests ops-infra; do _rw_lens_reply "$l" '[]'; done
}

# _rw_finding <id> <target> <severity> <location> <summary> <detail> [claims-json]
_rw_finding() {
    jq -nc --arg id "$1" --arg t "$2" --arg s "$3" --arg l "$4" --arg sm "$5" --arg d "$6" \
        --argjson claims "${7:-null}" '
        {id: $id, target: $t, severity: $s, location: $l, summary: $sm, detail: $d}
        + (if $claims == null then {} else {claims: $claims, asserts_existing_code: true} end)'
}

# A claim that really is in app/Foo.php at the cited line.
_rw_good_claim() { jq -nc --arg q "$RW_QUOTE" '[{path: "app/Foo.php", line: 3, quote: $q}]'; }
# A claim whose quote is nowhere in the cited file: refuted.
_rw_refuted_claim() { jq -nc --arg q "$RW_ABSENT_QUOTE" '[{path: "resources/js/App.vue", line: 1, quote: $q}]'; }
# A claim whose quote is in the file, but far from the cited line: unverified.
_rw_unverified_claim() { jq -nc --arg q "$RW_FAR_QUOTE" '[{path: "app/Foo.php", line: 3, quote: $q}]'; }

# _rw_cody_finding — the standard real blocking finding for cody.
_rw_cody_finding() {
    _rw_finding f1 cody blocking "app/Foo.php:3" "$RW_SUM_CODY" "$RW_DET_CODY" "$(_rw_good_claim)"
}
_rw_human_finding() {
    _rw_finding f1 human blocking "app/Foo.php:3" "$RW_SUM_HUMAN" "$RW_DET_HUMAN" "$(_rw_good_claim)"
}

# ---------------------------------------------------------------------------
# Harness: repo, crew, job

# _rw_seed_branch <branch> — local-only branch, one commit ahead of origin/main,
# touching a UI file and a PHP file whose line 3 carries the claim marker.
_rw_seed_branch() {
    (
        cd "$REPO"
        git checkout -q -B "$1" origin/main
        mkdir -p app resources/js
        {
            printf '<?php\nfunction provision($isApache) {\n    if ($isApache) { // %s\n        return 1;\n    }\n}\n' "$RW_CLAIM_MARKER"
            local i
            for i in $(seq 1 30); do printf '// pad %s\n' "$i"; done
            printf '%s\n' "$RW_FAR_QUOTE"
        } > app/Foo.php
        printf '<template><div>hello</div></template>\n' > resources/js/App.vue
        git add app/Foo.php resources/js/App.vue
        git commit -q -m "feature work for $1"
        git checkout -q main
    ) >/dev/null 2>&1
}

# _rw_lenses <jq-filter> — the default lenses object, adjusted.
_rw_lenses() { printf '%s' "$RW_LENSES" | jq -c "${1:-.}"; }

# _rw_crew <lenses-json|null> [gates-mode] — the resolved `.crew` snapshot. One
# passing blocking gate; RW_PHI=true makes the repo phi_sensitive.
_rw_crew() {
    jq -nc --argjson lenses "$1" --arg gm "${2:-enforce}" --argjson phi "${RW_PHI:-false}" '{
        version: 1, source_ref: "origin/main", source_sha: "abc", phi_sensitive: $phi,
        gates: {mode: $gm, max_attempts: 3, budget_minutes: 15,
                checks: [{name: "fine", run: "true", when: null, blocking: true, where: "any",
                          timeout_s: 60, hint: null}]},
        lenses: $lenses}'
}

# _rw_job <id> <crew-json> [extra-jq] — a ready main-dir job on its own seeded branch.
_rw_job() {
    local id="$1" crew="$2" extra="${3:-.}"
    _rw_seed_branch "feature/rw-$id"
    make_job "$id" "ready" \
        '.isolation = "main-dir"
         | .repo = "rwrepo"
         | .repo_path = "'"$REPO"'"
         | .base_ref = "origin/main"
         | .branch = "feature/rw-'"$id"'"
         | .plan_path = "'"$MOTHER_ROOT/plans/$id.md"'"
         | .log_path = "'"$LOGS_DIR/$id.log"'"
         | .suggested_config = {
               "cody":  {"model":"sonnet","effort":"medium","rationale":"test"},
               "redd":  {"model":"sonnet","effort":"medium","rationale":"test"},
               "marty": {"model":"sonnet","effort":"medium","rationale":"test"},
               "perri": {"model":"sonnet","effort":"medium","rationale":"test"}
           }
         | .crew = '"$crew"'
         | ('"$extra"')'
    mkdir -p "$MOTHER_ROOT/plans"
    make_plan "$MOTHER_ROOT/plans/$id.md"
    # adherence-review reads the plan from the legacy events/<id>-plan.md.
    make_plan "$EVENTS_DIR/$id-plan.md"
    touch "$LOGS_DIR/$id.log"
}

# _rw_pr <id> — the open (non-draft) PR the worker "opens" for job <id>.
_rw_pr() { gh_mock_set_pr "$RW_PR" OPEN "feature/rw-$1"; }

_rw_run() {
    run mother-run-job "$1"
    echo "$output"
}

_rw_bg_run() {
    mother-run-job "$1" >"$MOTHER_ROOT/run-job.out" 2>&1 3>&- &
    GL_BG_PID=$!
}

# _rw_wait_activity <id> <activity> — poll (<= 30s) until the job shows it; fails
# early when the background supervisor has already exited.
_rw_wait_activity() {
    local id="$1" want="$2" i act=""
    for i in $(seq 1 150); do
        act=$(jq -r '.activity // ""' "$JOBS_DIR/$id.json" 2>/dev/null)
        [ "$act" = "$want" ] && return 0
        kill -0 "$GL_BG_PID" 2>/dev/null || return 1
        sleep 0.2
    done
    return 1
}

# _rw_finish — release everything and wait for the background supervisor.
_rw_finish() {
    touch "$MOTHER_ROOT/release"
    wait "$GL_BG_PID" || true
    GL_BG_PID=""
}

_rw_assert_not() {
    if "$@"; then
        echo "unexpectedly succeeded: $*" >&2
        return 1
    fi
}

_rw_job_json() { jq -r "$2" "$JOBS_DIR/$1.json"; }
_rw_head() { git -C "$REPO" rev-parse "refs/heads/$1"; }
_rw_workers() { cat "$MOTHER_ROOT/ge-count" 2>/dev/null || echo 0; }
_rw_ev() { jq -s -e "$2" "$EVENTS_DIR/$1.jsonl" >/dev/null; }
_rw_argv_flag() { awk -v f="$2" '$0 == f {getline; print; exit}' "$MOTHER_ROOT/argv.$1" 2>/dev/null; }
_rw_argv_has() { grep -qxF -- "$2" "$MOTHER_ROOT/argv.$1" 2>/dev/null; }

# Reviewer views. <key> is archie or perri-lens.<lens>.
_rw_rv_count() { cat "$MOTHER_ROOT/rv-seq.$1" 2>/dev/null || echo 0; }
_rw_rv_flag() { awk -v f="$3" '$0 == f {getline; print; exit}' "$MOTHER_ROOT/rv-argv.$1.$2" 2>/dev/null; }
_rw_rv_keys() { cut -d' ' -f1 "$MOTHER_ROOT/rv-log" 2>/dev/null | sort | tr '\n' ' ' | sed 's/ $//'; }
_rw_rv_lines() { if [ -f "$MOTHER_ROOT/rv-log" ]; then wc -l < "$MOTHER_ROOT/rv-log" | tr -d ' '; else echo 0; fi; }

# _rw_lens <id> <lens> <jq-field> — a field of one entry of .review_wave.lenses.
_rw_lens() {
    jq -r --arg l "$2" '.review_wave.lenses[] | select(.lens == $l) | '"$3" "$JOBS_DIR/$1.json"
}

# gh call-log views.
_rw_undo_calls()  { gh_mock_calls | grep -n -E "^pr ready ${RW_PR} --undo" | cut -d: -f1; }
_rw_ready_calls() { gh_mock_calls | grep -n -E "^pr ready ${RW_PR}( |\$)" | grep -v -- '--undo' | cut -d: -f1; }
_rw_edit_calls()  { gh_mock_calls | grep -n -E "^pr edit ${RW_PR} .*--body-file" | cut -d: -f1; }

# _rw_block — the mother:review block of a PR body on stdin (markers included).
_rw_block() {
    awk '/<!-- mother:review -->/ {f = 1} f {print} /<!-- \/mother:review -->/ {f = 0}'
}

# _rw_ev_ms <id> <kind> — epoch ms of the first event of <kind>.
_rw_ev_ms() {
    jq -s -r --arg k "$2" '
        [.[] | select(.kind == $k)][0].ts as $t
        | (($t | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) * 1000)
          + ((($t | capture("\\.(?<m>[0-9]+)Z$").m) // "0") | tonumber)' "$EVENTS_DIR/$1.jsonl"
}

# _rw_assert_no_text <id> <marker>... — none of the markers is in the job JSON or
# the event log (HC14-8).
_rw_assert_no_text() {
    local id="$1" m; shift
    for m in "$@"; do
        run grep -c "$m" "$JOBS_DIR/$id.json"
        [ "$output" = "0" ]
        run grep -c "$m" "$EVENTS_DIR/$id.jsonl"
        [ "$output" = "0" ]
    done
}

_rw_envelopes() {
    jq -c -s --arg job "$1" '
        to_entries[]
        | {v: 1, dir: "event", t: .value.kind, id: ((.key + 1) | tostring), ts: .value.ts,
           data: (.value.detail + {job: $job, category: "activity"})}' \
        "$EVENTS_DIR/$1.jsonl"
}

# _rw_contract <id> — the whole event log passes scripts/contract-check.sh.
_rw_contract() {
    _rw_envelopes "$1" > "$MOTHER_ROOT/all.ndjson"
    [ -s "$MOTHER_ROOT/all.ndjson" ]
    run "$_PLUGIN_DIR/scripts/contract-check.sh" "$MOTHER_ROOT/all.ndjson"
    echo "$output"
    [ "$status" -eq 0 ]
}

# _rw_hold <id> — a PR job whose correctness lens raises a blocking HUMAN finding;
# runs to the review hold and checks it got there.
_rw_hold() {
    local id="$1"
    _rw_lens_reply correctness "[$(_rw_human_finding)]"
    _rw_pr "$id"
    _rw_job "$id" "$(_rw_crew "$RW_LENSES")"
    _rw_run "$id"
    [ "$(_rw_job_json "$id" '.state')" = "awaiting" ]
    [ "$(_rw_job_json "$id" '.activity')" = "review_hold" ]
}

