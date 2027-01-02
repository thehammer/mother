#!/usr/bin/env bash
# lib/prbody.sh — Mother-owned blocks inside a PR body, written idempotently.
#
# A block is the text between `<!-- mother:<name> -->` and
# `<!-- /mother:<name> -->` (markers on their own lines). Rewriting a block
# replaces it in place; text outside the markers is never touched. HC-08 writes
# the `gates` block; HC-14 writes the `review` block with the same writer.
#
# PR bodies go to GitHub: never put gate output (excerpts, logs) in a block.
# Sourced under `set -u`, bash 3.2. Functions return non-zero on gh failure and
# never `exit`.

# _prbody_compose <body-file> <name> <block-file> — prints the new body: the
# existing body with the named block replaced (first occurrence) or appended.
_prbody_compose() {
    local body_file="$1" name="$2" block_file="$3"
    awk -v op="<!-- mother:$name -->" -v cl="<!-- /mother:$name -->" -v blockf="$block_file" '
        function emit(   l) {
            print op
            while ((getline l < blockf) > 0) print l
            close(blockf)
            print cl
        }
        { line = $0; sub(/[ \t\r]+$/, "", line) }
        line == op { if (!done) { emit(); done = 1 }; skip = 1; nheld = 0; next }
        skip && line == cl { skip = 0; next }
        skip { held[++nheld] = $0; next }
        { print; n++ }
        END {
            # An opening marker with no closing one: keep what followed it.
            if (skip) for (i = 1; i <= nheld; i++) print held[i]
            if (!done) { if (n > 0) print ""; emit() }
        }
    ' "$body_file"
}

# mother_prbody_upsert <pr-url> <name> <block-file>
# Reads the PR body (`gh pr view --json body`), replaces or appends the named
# block with the contents of <block-file>, and writes it back with
# `gh pr edit --body-file`.
mother_prbody_upsert() {
    local url="$1" name="$2" block_file="$3" tmp_body tmp_new rc=0
    command -v gh >/dev/null 2>&1 || return 1
    tmp_body=$(mktemp "${TMPDIR:-/tmp}/mother-prbody.XXXXXX") || return 1
    tmp_new=$(mktemp "${TMPDIR:-/tmp}/mother-prbody-new.XXXXXX") || { rm -f "$tmp_body"; return 1; }
    if gh pr view "$url" --json body --jq '.body // ""' >"$tmp_body" 2>/dev/null \
        && _prbody_compose "$tmp_body" "$name" "$block_file" >"$tmp_new" \
        && gh pr edit "$url" --body-file "$tmp_new" >/dev/null 2>&1; then
        rc=0
    else
        rc=1
    fi
    rm -f "$tmp_body" "$tmp_new"
    return "$rc"
}

# mother_prbody_gates_block <gates-json> — prints the markdown body of the
# `gates` block from a job's `.gates` object: an incomplete or override line
# first, then one row per gate (name and result only).
mother_prbody_gates_block() {
    printf '%s' "$1" | jq -r '
        . as $g
        | ([($g.results // [])[] | select(.result == "unavailable") | .name]) as $nr
        | "### Mother quality gates",
          "",
          (if $g.status == "incomplete" then "**Gates incomplete: \($nr | join(", ")) did not run**", "" else empty end),
          (if $g.override != null then
              "**Opened with red gates (operator override): \(($g.override.red // []) | join(", "))**", ""
           else empty end),
          "| Gate | Result |",
          "|---|---|",
          (($g.results // [])[] |
              "| `\(.name)` | \(.result)"
              + (if .result == "unavailable" and .unavailable_reason != null then " (\(.unavailable_reason))"
                 elif .result == "skipped" and .skip_reason != null then " (\(.skip_reason))"
                 elif .result == "failed" and .blocking == false then " (advisory)"
                 else "" end)
              + " |"),
          "",
          "_Attempt \($g.attempt // 1)/\($g.max_attempts // "?") on `\(($g.head_sha // "") | .[0:7])`, posture \($g.posture // "normal")._"'
}

# mother_prbody_write_gates <pr-url> <gates-json> — renders the `gates` block
# from a job's `.gates` object and upserts it into the PR body.
mother_prbody_write_gates() {
    local url="$1" block_file rc
    block_file=$(mktemp "${TMPDIR:-/tmp}/mother-gates-block.XXXXXX") || return 1
    mother_prbody_gates_block "$2" >"$block_file" 2>/dev/null
    mother_prbody_upsert "$url" gates "$block_file"
    rc=$?
    rm -f "$block_file"
    return "$rc"
}

# mother_prbody_review_block <merged-json-file|""> <review-wave-json> [override 0|1] [answers-file]
# Prints the markdown body of the `review` block (HC-14): a do-not-merge line
# while blocking findings are unanswered, the reviews that did not run, every
# blocking finding with its answer (the summary only for a fixed one; lens,
# severity and id otherwise), one line per actionable advisory as
# `- [<lens>] <severity>: <summary>` (coverage gaps as `[coverage]`) and the
# refuted-claim count. With override=1 (the operator opened it anyway) the other
# open blocking items are listed too. The repo may be public, so dismissal
# reasons and the text of open findings stay in Mother's local records, and `@`
# is stripped so nothing here mentions anyone.
mother_prbody_review_block() {
    local merged="${1:-}" wave="$2" override="${3:-0}" answers="${4:-}" doc='{}' earlier='[]' job=""
    [ -n "$merged" ] && [ -r "$merged" ] && doc=$(cat "$merged")
    if [ -n "$answers" ]; then
        job=${answers%/answers/*}
        job=${job##*/}
        earlier=$(_prbody_earlier_answers "$answers" "$(printf '%s' "$wave" | jq -r '.cycle // 0')")
    fi
    jq -rn --argjson m "$doc" --argjson w "$wave" --argjson ov "$override" --arg job "$job" --argjson e "$earlier" "$_MOTHER_ANSWERABLE_JQ"'
        def oneline: gsub("[\r\n]+"; " ");
        def lenstag: if .kind == "coverage_gap" then "coverage"
                     elif .kind == "lens_error" then (.location // "lens")
                     else ((.lenses // []) | if length == 0 then "review" else join(",") end) end;
        def text: if .kind == "coverage_gap" then "\(.location) was not examined by any lens"
                  elif .kind == "lens_error" then "lens did not complete (\(.reason // "error"))"
                  else (.summary // .detail // "(no summary)") | oneline end;
        ($m.actionable // []) as $act
        | [$act[] | select(.severity == "advisory")] as $adv
        | [$act[] | select(is_answerable)] as $blk
        | (if $ov == 1 then [$act[] | select(.severity == "blocking" and (is_answerable | not))] else [] end) as $open
        | (($ov == 1 or $w.status == "held") and ($w.adherence.verdict // "") == "fail") as $adh_open
        | (($w.lenses // []) | map(select(.state != "skipped") | .reviewer)) as $ran
        | (($w.lenses // []) | map(select(.state == "skipped") | "\(.reviewer) (\(.skip_reason // "-"))")) as $skipped
        | ($w.not_run // []) as $nr
        | ([$w.findings[]? | select(.answer == "unanswered")] | length) as $un
        | def withheld: "- [\(lenstag)] \(.severity) \(.id)";
          def entry:
              .id as $id
              | ([$w.findings[]? | select(.id == $id)] | first) as $f
              | if $f.answer == "fixed" then "- [\(lenstag)] \(text) — fixed in \(($f.commit // "")[0:7])"
                elif $f.answer == "dismissed" then "\(withheld) — dismissed"
                else "\(withheld) — no answer" end;
          "### Mother review wave",
          "",
          (if $ov == 1 then "**Opened with open review findings (operator override); they are listed below.**", ""
           elif $w.outcome == "unanswered" and $un > 0 then
              "**Do not merge yet: \($un) blocking \(if $un == 1 then "finding has" else "findings have" end) no answer.**", ""
           else empty end),
          (if ($nr | length) > 0 then
              "**" + (if any($w.lenses[]?; .state == "done") then "Some reviews did not run" else "Reviews did not run" end)
              + ": \($nr | map("\(.lens) (\(.reason))") | join(", ")).**", ""
           else empty end),
          (if $w.mode == "observe" then "_Observe mode: each blocking finding gets one answer turn; the lenses are not run again._", "" else empty end),
          "_Cycle \($w.cycle // 1); reviewers: \((["archie:adherence"] + $ran) | join(", "))"
            + (if ($skipped | length) > 0 then "; skipped: \($skipped | join(", "))" else "" end)
            + ". Refuted claims: \(($m.refuted // []) | length) (never sent to the worker)._",
          "",
          (if ($blk | length) + ($open | length) + ($adv | length) == 0 and ($adh_open | not) then
             (if ($nr | length) == 0 then "No advisories." else empty end)
           else
             ($blk[] | entry),
             ($open[] | "\(withheld) — open"),
             (if $adh_open then "- [adherence] advisory: the plan-adherence review did not pass (see `mother status`)" else empty end),
             ($adv[] | "- [\(lenstag)] \(.severity): \(text)")
           end),
          (if ($e | length) > 0 then
              "", "Answered in earlier cycles (reviewed again since):",
              ($e[] | if .answer == "dismissed" then "- [\(.lenses)] blocking \(.id) — cycle \(.cycle): dismissed"
                      else "- [\(.lenses)] blocking \(.id) — cycle \(.cycle): reported fixed in \(.commit[0:7])" end)
           else empty end),
          (if $w.mode == "observe"
              and (any($w.findings[]?; .answer == "fixed")
                   or ($w.answer_turn.head_moved == true and $w.answer_turn.cycle == $w.cycle)) then
              "", "Reviewed at \(($w.head_sha // "")[0:7]). Fixes made after that commit were not reviewed again by the lenses."
           else empty end),
          (if $job != "" then "", "Full finding text: `mother status \($job)`." else empty end)
        | gsub("@+(?=[A-Za-z0-9_-])"; "")'
}

# _prbody_earlier_answers <current-answers-file> <current-cycle> — the answers
# given in earlier cycles, with each finding's lens and summary from that
# cycle's merged findings.
_prbody_earlier_answers() {
    local dir k=1 out='[]' file merged
    dir=$(dirname "$1")
    while [ "$k" -lt "$2" ]; do
        file="$dir/c$k.json"
        merged="$dir/../wave/c$k/merged.json"
        if [ -s "$file" ] && [ -r "$merged" ]; then
            out=$(jq -c --argjson k "$k" --argjson out "$out" --slurpfile m "$merged" '
                .answers as $a
                | $out + [($m[0].actionable // [])[] | select($a[.id] != null)
                    | {cycle: $k, id, lenses: ((.lenses // []) | join(",")),
                       answer: $a[.id].answer, commit: ($a[.id].commit // "")}]' "$file" 2>/dev/null) \
                || out='[]'
        fi
        k=$((k + 1))
    done
    printf '%s' "$out"
}

# mother_prbody_write_review <pr-url> <merged-json-file|""> <review-wave-json> [override 0|1] [answers-file]
mother_prbody_write_review() {
    local url="$1" block_file rc
    # With the observe fix turned off, observe mode writes nothing to the PR.
    if [ "$(printf '%s' "$3" | jq -r '.mode // ""')" = "observe" ] && [ "$(mother_lenses_observe_fix)" = "0" ]; then
        return 0
    fi
    block_file=$(mktemp "${TMPDIR:-/tmp}/mother-review-block.XXXXXX") || return 1
    mother_prbody_review_block "$2" "$3" "${4:-0}" "${5:-}" >"$block_file" 2>/dev/null || { rm -f "$block_file"; return 1; }
    mother_prbody_upsert "$url" review "$block_file"
    rc=$?
    rm -f "$block_file"
    return "$rc"
}
