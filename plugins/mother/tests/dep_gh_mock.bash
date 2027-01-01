#!/usr/bin/env bash
# dep_gh_mock.bash — the `gh` stand-in for the dependency-gate tests
# (dependencies.bats, replace_dep.bats). Load after test_helper.
#
# Every argv is appended to $MOTHER_ROOT/gh-calls.
#
# Answers:
#   gh pr view <url> --json ...      the gh_fix_pr fixture for <url>, else a PR built
#                                    from the MOCK_GH_* variables below
#   gh pr list --repo o/r --head b   the gh_fix_head fixtures for that repo+branch, else []
#   gh api repos/o/r/compare/S...B   the gh_fix_compare fixture (B url-encoded), else
#                                    {"status":"diverged"}
#   gh api repos/o/r                 {"default_branch": ...}
# `--jq`/`-q` is applied when given, as real gh does.
#
# Environment knobs:
#   MOCK_GH_STATE           OPEN|MERGED|CLOSED for a PR with no fixture (default OPEN)
#   MOCK_GH_BASE            its baseRefName (default main; set EMPTY to omit the field)
#   MOCK_GH_SHA             its merge commit sha when MERGED
#   MOCK_GH_DEFAULT_BRANCH  default branch of a repo with no gh_fix_default (default main)
#   MOCK_GH_EXIT            non-zero: every call fails with this status
#   MOCK_GH_FAIL            words from "view list compare repo": only those calls fail

FIX_REPO="Carefeed/test"

_install_gh() {
    mkdir -p "$MOTHER_ROOT/ghfx/pr" "$MOTHER_ROOT/ghfx/head" \
        "$MOTHER_ROOT/ghfx/compare" "$MOTHER_ROOT/ghfx/repo"
    cat > "$_MOCK_BIN/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${MOTHER_ROOT:?}/gh-calls"
fx="$MOTHER_ROOT/ghfx"
if [ "${MOCK_GH_EXIT:-0}" != "0" ]; then
    echo "gh: simulated failure" >&2
    exit "${MOCK_GH_EXIT}"
fi
key() { printf '%s' "$1" | tr -c 'a-zA-Z0-9' '_'; }
fail_if() {
    case " ${MOCK_GH_FAIL:-} " in
        *" $1 "*) echo "gh: simulated $1 failure (HTTP 502)" >&2; exit 1 ;;
    esac
}
expr=""; head=""; repo=""; prev=""; path=""
for a in "$@"; do
    case "$prev" in
        --jq|-q) expr="$a" ;;
        --head) head="$a" ;;
        --repo|-R) repo="$a" ;;
    esac
    case "$a" in repos/*|/repos/*) path="${a#/}" ;; esac
    prev="$a"
done
emit() { if [ -n "$expr" ]; then printf '%s' "$1" | jq -r "$expr"; else printf '%s\n' "$1"; fi; }

case "${1:-} ${2:-}" in
    "pr view")
        fail_if view
        f="$fx/pr/$(key "${3:-}").json"
        if [ -f "$f" ]; then
            emit "$(cat "$f")"
        else
            emit "$(jq -nc --arg s "${MOCK_GH_STATE:-OPEN}" --arg b "${MOCK_GH_BASE-main}" \
                --arg sha "${MOCK_GH_SHA:-abababababababababababababababababababab}" '
                {state: $s,
                 mergeCommit: (if $s == "MERGED" then {oid: $sha} else null end),
                 mergedAt: (if $s == "MERGED" then "2026-09-10T12:00:00Z" else null end)}
                + (if $b == "" then {} else {baseRefName: $b} end)')"
        fi
        ;;
    "pr list")
        fail_if list
        f="$fx/head/$(key "$repo|$head").json"
        if [ -f "$f" ]; then emit "$(cat "$f")"; else emit "[]"; fi
        ;;
    "api "*)
        case "$path" in
            repos/*/*/compare/*)
                fail_if compare
                rest="${path#repos/}"
                o_r="${rest%%/compare/*}"
                spec="${rest#*/compare/}"; spec="${spec%%\?*}"
                f="$fx/compare/$(key "$o_r|${spec%%...*}|${spec#*...}")"
                st="diverged"
                [ -f "$f" ] && st=$(cat "$f")
                if [ "$st" = "404" ]; then
                    # Real gh: error body on STDOUT, message on stderr, exit 1.
                    echo '{"message":"Not Found","status":"404"}'
                    echo "gh: Not Found (HTTP 404)" >&2
                    exit 1
                fi
                emit "$(jq -nc --arg s "$st" '{status: $s}')"
                ;;
            repos/*/*/*)
                emit "[]"
                ;;
            repos/*/*)
                fail_if repo
                f="$fx/repo/$(key "${path#repos/}")"
                db="${MOCK_GH_DEFAULT_BRANCH:-main}"
                [ -f "$f" ] && db=$(cat "$f")
                emit "$(jq -nc --arg b "$db" '{default_branch: $b}')"
                ;;
            *) echo "[]" ;;
        esac
        ;;
    *) echo "" ;;
esac
exit 0
GH
    chmod +x "$_MOCK_BIN/gh"
}

_gh_call_count() {
    if [ -f "$MOTHER_ROOT/gh-calls" ]; then
        wc -l < "$MOTHER_ROOT/gh-calls" | tr -d ' '
    else
        echo 0
    fi
}

_fix_key() { printf '%s' "$1" | tr -c 'a-zA-Z0-9' '_'; }

# gh_url <number> [owner/repo]
gh_url() { echo "https://github.com/${2:-$FIX_REPO}/pull/$1"; }

# gh_sha <number> — the merge commit sha the fixtures give PR <number>.
gh_sha() { printf '%040d' "$1"; }

# gh_fix_pr <number> <OPEN|MERGED|CLOSED> <base> [mergedAt] [owner/repo]
gh_fix_pr() {
    local n="$1" state="$2" base="$3" at="${4:-2026-09-10T12:00:00Z}" repo="${5:-$FIX_REPO}"
    jq -nc --arg s "$state" --arg b "$base" --arg sha "$(gh_sha "$n")" --arg at "$at" '
        {state: $s, baseRefName: $b,
         mergeCommit: (if $s == "MERGED" then {oid: $sha} else null end),
         mergedAt: (if $s == "MERGED" then $at else null end)}' \
        > "$MOTHER_ROOT/ghfx/pr/$(_fix_key "$(gh_url "$n" "$repo")").json"
}

# gh_fix_head <head-branch> <number> <state> <base> [mergedAt] [isCrossRepository] [owner/repo]
#   Adds a PR to `gh pr list --head <head-branch>` (replacing an entry with the same number).
gh_fix_head() {
    local head="$1" n="$2" state="$3" base="$4" at="${5:-2026-09-11T12:00:00Z}"
    local cross="${6:-false}" repo="${7:-$FIX_REPO}" f cur='[]'
    f="$MOTHER_ROOT/ghfx/head/$(_fix_key "$repo|$head").json"
    [ -f "$f" ] && cur=$(cat "$f")
    printf '%s' "$cur" | jq -c --argjson n "$n" --arg u "$(gh_url "$n" "$repo")" --arg s "$state" \
        --arg b "$base" --arg sha "$(gh_sha "$n")" --arg at "$at" --argjson c "$cross" --arg h "$head" '
        map(select(.number != $n)) + [{number: $n, url: $u, state: $s, baseRefName: $b,
            headRefName: $h, isCrossRepository: $c,
            mergeCommit: (if $s == "MERGED" then {oid: $sha} else null end),
            mergedAt: (if $s == "MERGED" then $at else null end)}]' > "$f"
    gh_fix_pr "$n" "$state" "$base" "$at" "$repo"
}

# gh_fix_compare <merge-sha> <branch> <ahead|identical|behind|diverged|404> [owner/repo]
#   "Does <branch> contain <merge-sha>?"
gh_fix_compare() {
    local sha="$1" branch="$2" status="$3" repo="${4:-$FIX_REPO}"
    local enc="${branch//\//%2F}"
    printf '%s' "$status" > "$MOTHER_ROOT/ghfx/compare/$(_fix_key "$repo|$sha|$enc")"
}

# gh_fix_default <owner/repo> <branch>
gh_fix_default() {
    printf '%s' "$2" > "$MOTHER_ROOT/ghfx/repo/$(_fix_key "$1")"
}
