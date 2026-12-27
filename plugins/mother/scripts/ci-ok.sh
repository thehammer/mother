#!/usr/bin/env bash
# ci-ok.sh — the verdict of the one required PR check, `ci-ok`. Fails closed.
#
# Usage: ci-ok.sh <needs-json-file-or-env-var-name> <timings dir>
#
# The first argument names the environment variable holding GitHub's `toJSON(needs)` (when it looks like
# one: ^[A-Z_][A-Z0-9_]*$), otherwise a file holding it. <timings dir> holds one subdir per shard timings
# artifact (see `test-shards.sh verify-ran`). Env: SHARDS, WORKER_SHARDS, GITHUB_STEP_SUMMARY (optional).
#
# Exit 1, with one `::error::` line per reason, when:
#   a) any needed job's result is not `success`
#   b) the JSON lacks one of EXPECTED_JOBS (or isn't a JSON object)
#   c) the timings don't show every assigned file ran exactly once (skipped when (a) already failed)
# Requires jq. Bash-3.2-safe.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
EXPECTED_JOBS="go shard-plan bats bats-macos bats-worker-mode"

nerrors=0
job_failed=0

err() {
    echo "::error::ci-ok: $*"
    nerrors=$((nerrors + 1))
}

_is_pos_int() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ "$1" -ge 1 ]
}

check_needs() { # <json>
    local json="$1" kind rows job result
    # An explicit type check: some jq versions exit 0 on empty input.
    kind="$(printf '%s' "$json" | jq -r 'type' 2>/dev/null)" || kind=""
    if [ "$kind" != object ]; then
        err "the needs input is not a JSON object"
        return 0
    fi
    rows="$(printf '%s' "$json" | jq -r '
        to_entries[]
        | [.key, (if (.value | type) == "object" then (.value.result // "missing") else "missing" end | tostring)]
        | @tsv')" || { err "could not read the job results"; job_failed=1; return 0; }

    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
        {
            echo "| job | result |"
            echo "|---|---|"
            printf '%s\n' "$rows" | awk -F'\t' 'NF { printf "| %s | %s |\n", $1, $2 }'
        } >> "$GITHUB_STEP_SUMMARY"
    fi

    while IFS="$(printf '\t')" read -r job result; do
        [ -n "$job" ] || continue
        [ "$result" = success ] && continue
        err "job $job result is '$result' (want success)"
        job_failed=1
    done <<EOF2
$rows
EOF2

    for job in $EXPECTED_JOBS; do
        printf '%s\n' "$rows" | cut -f1 | grep -qxF -- "$job" || err "expected job $job is missing from needs"
    done
}

check_ran() { # <timings dir>
    local dir="$1" var ok=1 out line
    for var in SHARDS WORKER_SHARDS; do
        _is_pos_int "${!var:-}" || { err "$var must be a positive integer, got '${!var:-}'"; ok=0; }
    done
    [ "$ok" -eq 1 ] || return 0
    if ! out="$("$SCRIPT_DIR/test-shards.sh" verify-ran "$dir" "$SHARDS" "$WORKER_SHARDS" 2>&1)"; then
        [ -n "$out" ] || out="verify-ran failed without a message"
        while IFS= read -r line; do
            err "$line"
        done <<EOF2
$out
EOF2
    else
        echo "$out"
    fi
}

main() {
    if [ "$#" -ne 2 ]; then
        err "usage: ci-ok.sh <needs-json-file-or-env-var-name> <timings dir>"
        return 1
    fi
    local src="$1" dir="$2" json=""
    if [[ "$src" =~ ^[A-Z_][A-Z0-9_]*$ ]]; then
        json="${!src:-}"
    elif [ -f "$src" ]; then
        json="$(cat "$src")"
    fi
    check_needs "$json"

    if [ "$job_failed" -ne 0 ]; then
        echo "ci-ok: skipping the ran-exactly-once check: a job did not succeed, so timings may well be missing"
    else
        check_ran "$dir"
    fi

    [ "$nerrors" -eq 0 ] || return 1
    echo "ci-ok: all needed jobs succeeded and every assigned file ran exactly once"
}

main "$@"
