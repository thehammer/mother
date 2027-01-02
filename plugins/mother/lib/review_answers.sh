#!/usr/bin/env bash
# lib/review_answers.sh — answers to blocking review-wave findings.
#
# Every blocking finding of a wave cycle needs an answer (`mother finding
# answer`): fixed in a newer (and, for a PR job, pushed) commit, or dismissed
# with a reason. Answers live in $MOTHER_ROOT/crew/<id>/answers/c<N>.json,
# never in wave/c<N>/ (that directory is cleared and read by the merge).
# Finding text and reasons stay in side files: job JSON and events carry ids,
# lens names, states and commit shas only.
#
# Sourced by bin/mother and bin/mother-run-job under `set -u` (bash 3.2).
# The caller provides _with_lock, _atomic_write and (for PR jobs)
# mother_remote_contains_commit. Functions never `exit`.

# The one place that says which findings need an answer.
_MOTHER_ANSWERABLE_JQ='
    def is_answerable: .severity == "blocking" and ((.kind // "") | IN("lens_error", "merge_error", "coverage_gap") | not);
    def answerable: [(.actionable // [])[] | select(is_answerable)];
    # Only a person can decide a human-target or phi-security finding.
    def is_dismissable: .target != "human" and (((.lenses // []) | index("phi-security")) == null);'

# mother_answers_required <merged-json-file|""> — the findings that need an
# answer, as a JSON array ([] when there is no merged file).
mother_answers_required() {
    local merged="${1:-}" out=""
    if [ -n "$merged" ] && [ -r "$merged" ]; then
        out=$(jq -c "$_MOTHER_ANSWERABLE_JQ answerable" "$merged" 2>/dev/null) || out=""
    fi
    [ -n "$out" ] || out='[]'
    printf '%s\n' "$out"
}

mother_answers_file() { printf '%s/crew/%s/answers/c%s.json' "$MOTHER_ROOT" "$1" "$2"; }

# mother_answers_doc <answers-file|""> — the file's JSON object, or {} when it is
# missing, empty or not an object.
mother_answers_doc() {
    if [ -s "${1:-}" ] && jq -e 'type == "object"' "$1" >/dev/null 2>&1; then
        cat "$1"
    else
        echo '{}'
    fi
}

# mother_answers_dismissable <required-json> <finding-id> — may a worker dismiss it?
mother_answers_dismissable() {
    printf '%s' "$1" | jq -e --arg id "$2" "$_MOTHER_ANSWERABLE_JQ"'
        first(.[] | select(.id == $id)) | is_dismissable' >/dev/null
}

# mother_lenses_observe_fix — prints 0 when MOTHER_LENSES_OBSERVE_FIX=0 is set in
# the environment or config.env, else 1.
mother_lenses_observe_fix() {
    (
        if [ -z "${MOTHER_LENSES_OBSERVE_FIX:-}" ]; then
            type mother_config_load >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/config.sh" 2>/dev/null
            mother_config_load >/dev/null 2>&1
        fi
        if [ "${MOTHER_LENSES_OBSERVE_FIX:-1}" = "0" ]; then echo 0; else echo 1; fi
    )
}

# mother_answers_clean_reason <text> — one line, no control characters, no HTML
# comment markers (they delimit Mother's PR-body blocks), at most 300 characters.
mother_answers_clean_reason() {
    jq -rn --arg r "$1" '
        def scrub: if test("<!--|-->") then gsub("<!--|-->"; "") | scrub else . end;
        $r | gsub("[\\r\\n\\t]+"; " ") | gsub("[\\x{00}-\\x{1f}\\x{7f}-\\x{9f}\\x{2028}\\x{2029}]"; "")
           | scrub | gsub("^ +| +$"; "") | .[0:300]'
}

# _mother_answers_apply <file> <cycle> <finding-id> <fixed|dismissed> <reason> <commit>
_mother_answers_apply() {
    local file="$1" cur new
    cur=$(mother_answers_doc "$file")
    new=$(printf '%s' "$cur" | jq -c --argjson n "$2" --arg id "$3" --arg a "$4" --arg r "$5" --arg c "$6" \
        --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        .cycle = $n
        | .answers[$id] = {answer: $a, reason: (if $r == "" then null else $r end),
                           commit: (if $c == "" then null else $c end), at: $at}') || return 1
    _atomic_write "$file" "$new"
}

# mother_answers_record <id> <cycle> <finding-id> <fixed|dismissed> <reason> <commit>
# Answering again replaces the earlier answer.
mother_answers_record() {
    local file
    file=$(mother_answers_file "$1" "$2")
    mkdir -p "$(dirname "$file")" || return 1
    _with_lock "$file" _mother_answers_apply "$file" "$2" "$3" "$4" "$5" "$6"
}

# _mother_answers_fix_ok <work_dir> <commit> <reviewed-sha> <pushed-branch|"">
# Prints the full sha when <commit> is a fix that counts: on HEAD, newer than
# the reviewed head and, unless <pushed-branch> is empty (no_pr), on origin.
_mother_answers_fix_ok() {
    local wd="$1" commit="$2" reviewed="$3" pushed_branch="$4" full
    [ -n "$commit" ] && [ -n "$reviewed" ] || return 1
    full=$(git -C "$wd" rev-parse --verify --quiet "$commit^{commit}" 2>/dev/null) || return 1
    git -C "$wd" merge-base --is-ancestor "$full" HEAD 2>/dev/null || return 1
    # Exit 1 is "not an ancestor"; anything else (unknown reviewed sha) is not proof.
    local rc=0
    git -C "$wd" merge-base --is-ancestor "$full" "$reviewed" 2>/dev/null || rc=$?
    [ "$rc" -eq 1 ] || return 1
    if [ -n "$pushed_branch" ]; then
        mother_remote_contains_commit "$wd" "$pushed_branch" "$full" || return 1
    fi
    printf '%s' "$full"
}

# mother_answers_check <required-json> <answers-file> <work_dir> <reviewed-sha> <pushed-branch|"">
# Prints [{id, lenses, target, answer: fixed|dismissed|unanswered, commit}].
# It checks that an answer exists and is well formed, not that a fix is right.
mother_answers_check() {
    local required="$1" file="$2" wd="$3" reviewed="$4" pushed_branch="$5"
    local doc fid given reason commit answer full out='[]'
    doc=$(mother_answers_doc "$file")
    while IFS= read -r fid; do
        [ -n "$fid" ] || continue
        given=$(printf '%s' "$doc" | jq -r --arg id "$fid" '.answers[$id].answer // ""' 2>/dev/null)
        answer=unanswered
        full=""
        case "$given" in
            fixed)
                commit=$(printf '%s' "$doc" | jq -r --arg id "$fid" '.answers[$id].commit // ""')
                full=$(_mother_answers_fix_ok "$wd" "$commit" "$reviewed" "$pushed_branch") && answer=fixed ;;
            dismissed)
                reason=$(printf '%s' "$doc" | jq -r --arg id "$fid" '.answers[$id].reason // ""')
                if [ -n "${reason// /}" ] && mother_answers_dismissable "$required" "$fid"; then answer=dismissed; fi ;;
        esac
        out=$(printf '%s' "$required" | jq -c --arg id "$fid" --arg a "$answer" --arg c "$full" --argjson out "$out" '
            $out + [first(.[] | select(.id == $id))
                    | {id, lenses: (.lenses // []), target, answer: $a,
                       commit: (if $a == "fixed" then $c else null end)}]')
    done < <(printf '%s' "$required" | jq -r '.[].id')
    printf '%s\n' "$out"
}

# mother_review_outcome <review-wave-json> <findings-json> <merge-failed 0|1>
# Prints {outcome, not_run: [{lens, reason}]}. First match wins. A lens skipped
# for path_scope or removed_by_plan is not a review that did not run.
mother_review_outcome() {
    jq -nc --argjson w "$1" --argjson f "$2" --argjson mf "$3" '
        ($w.lenses // []) as $l
        | [$l[] | select(.state == "done")] as $done
        | [$l[] | if .state == "error" then {lens, reason: "error"}
                  elif .state == "skipped" and (.skip_reason | IN("posture", "budget")) then {lens, reason: .skip_reason}
                  else empty end] as $missed
        | (if $mf == 1
           then [$done[] | {lens, reason: "merge_error"}] | if length == 0 then [{lens: "all", reason: "merge_error"}] else . end
           else [] end) as $unmerged
        | {outcome:
             (if any($f[]; .answer == "unanswered") then "unanswered"
              elif ($done | length) == 0 and ($missed | length) > 0 then "not_run"
              elif ($missed | length) > 0 or $mf == 1 then "incomplete"
              elif all($l[]; .state == "skipped") then "not_applicable"
              elif ($f | length) > 0 then "answered"
              else "clean" end),
           not_run: ($missed + $unmerged)}'
}

# mother_review_succeeded_detail <job_file> — the review keys of a `succeeded`
# event: {} without lenses; `review: not_run` when they are configured but no
# wave concluded.
mother_review_succeeded_detail() {
    jq -c '
        if (.crew.lenses | type) != "object" or (.kind // "") == "pipeline" then {}
        elif .review_wave.outcome != null then
            {review: .review_wave.outcome}
            + (if (.review_wave.answers.dismissed // 0) > 0 then {dismissed: .review_wave.answers.dismissed} else {} end)
            + (if ((.review_wave.not_run // []) | length) > 0 then {reviews_not_run: .review_wave.not_run} else {} end)
        else {review: "not_run", reviews_not_run: []} end' "$1" 2>/dev/null || echo '{}'
}
