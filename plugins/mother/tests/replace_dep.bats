#!/usr/bin/env bats
# replace_dep.bats — moving dependents from a replaced job to its replacement.
#
# When a job is cancelled and re-added under a new id, its dependents would
# stay blocked for ever. `mother replace-dep <old> <new>` and
# `mother add --replaces <old>` move them.

bats_require_minimum_version 1.5.0

load 'test_helper'
load 'dep_gh_mock'

setup() {
    setup_mother_env
    export MOTHER_DEP_PR_POLL_INTERVAL=3600
    export MOCK_GH_STATE=OPEN
    export MOCK_GH_EXIT=0
    unset MOCK_GH_BASE MOCK_GH_SHA MOCK_GH_DEFAULT_BRANCH MOCK_GH_FAIL
    _install_gh
    export FAKE_REPO="$MOTHER_ROOT/testrepo"
    git init -q "$FAKE_REPO"
}

teardown() {
    teardown_mother_env
}

# ---------------------------------------------------------------------------
# helpers

_st() {
    bash -c "set -u; source '$_LIB_DIR/state.sh'; $*"
}

# _dependent <id> <state> <dep...>
_dependent() {
    local id="$1" state="$2"; shift 2
    local deps
    deps=$(printf '%s\n' "$@" | jq -R . | jq -sc .)
    make_job "$id" "$state" ".depends_on = $deps"
}

_deps_of() { jq -c '.depends_on' "$JOBS_DIR/$1.json"; }

# Every event of <kind> on <id>, as compact detail JSON lines.
_details() {
    [ -f "$EVENTS_DIR/$1.jsonl" ] || return 0
    jq -c --arg k "$2" 'select(.kind == $k) | .detail' "$EVENTS_DIR/$1.jsonl"
}

_n_events() { _details "$1" "$2" | grep -c . || true; }

# Checksums of every job, event/plan, draft, checklist and archive file.
_snapshot() {
    local d
    for d in "$JOBS_DIR" "$EVENTS_DIR" "$ARCHIVE_DIR" "$DRAFTS_DIR" "$MOTHER_ROOT/crew"; do
        [ -d "$d" ] || continue
        find "$d" -type f -exec shasum {} +
    done | sort -k2
}

# The command failed for a real reason (not merely because it doesn't exist)
# and changed nothing. Usage: _assert_refused <snapshot-before> <substring...>
_assert_refused() {
    local before="$1"; shift
    [ "$status" -ne 0 ]
    [[ "$output" != *"unknown subcommand"* ]]
    [[ "$output" != *"unknown flag"* ]]
    local s
    for s in "$@"; do
        [[ "$output" == *"$s"* ]] || { echo "output lacks '$s': $output"; return 1; }
    done
    [ "$(_snapshot)" = "$before" ] || { echo "files changed"; return 1; }
}

# old-job (cancelled) and its replacement new-job (queued).
_old_and_new() {
    make_job old-job cancelled
    make_job new-job queued
}

_archive_job() {
    local id="$1"
    mkdir -p "$ARCHIVE_DIR/2026-09"
    mv "$JOBS_DIR/$id.json" "$ARCHIVE_DIR/2026-09/$id.json"
}

_add() {
    local plan="$MOTHER_ROOT/plan.md"
    make_plan "$plan"
    run --separate-stderr mother add --plan-file "$plan" --repo testrepo \
        --repo-path "$FAKE_REPO" --branch feature/test "$@"
}

# ===========================================================================
# replace-dep: moving
# ===========================================================================

@test "replace-dep moves every queued dependent, keeping order" {
    _old_and_new
    _dependent child-a queued keep-one old-job keep-two
    _dependent child-b queued old-job

    run mother replace-dep old-job new-job
    [ "$status" -eq 0 ]
    [ "$(_deps_of child-a)" = '["keep-one","new-job","keep-two"]' ]
    [ "$(_deps_of child-b)" = '["new-job"]' ]
    assert_job_field child-a '.state' "queued"
}

@test "replace-dep removes the duplicate when a dependent already names the new job" {
    _old_and_new
    _dependent child-a queued new-job other old-job
    _dependent child-b queued old-job new-job

    run mother replace-dep old-job new-job
    [ "$status" -eq 0 ]
    [ "$(_deps_of child-a)" = '["new-job","other"]' ]
    [ "$(_deps_of child-b)" = '["new-job"]' ]
}

@test "replace-dep clears a stale dep_wait" {
    _old_and_new
    make_job child-a queued '.depends_on = ["old-job"] | .dep_wait = {dep_id: "old-job", status: "blocked", reason: "dep_cancelled"}'

    run mother replace-dep old-job new-job
    [ "$status" -eq 0 ]
    assert_job_field child-a 'has("dep_wait")' "false"
}

@test "replace-dep links the two jobs and records job_replaced on the old one" {
    _old_and_new
    _dependent child-a queued old-job
    _dependent child-b queued old-job

    run mother replace-dep old-job new-job
    [ "$status" -eq 0 ]
    assert_job_field old-job '.replaced_by' "new-job"
    assert_job_field new-job '.replaces' "old-job"
    assert_job_field old-job '.state' "cancelled"
    [ "$(_n_events old-job job_replaced)" -eq 1 ]
    [ "$(_details old-job job_replaced | jq -r '.to')" = "new-job" ]
    [ "$(_details old-job job_replaced | jq -c '.moved | sort')" = '["child-a","child-b"]' ]
}

@test "replace-dep prints a line per job and then a count" {
    _old_and_new
    _dependent child-a queued old-job
    _dependent child-b queued old-job

    run mother replace-dep old-job new-job
    [ "$status" -eq 0 ]
    [[ "$output" == *"child-a"* ]]
    [[ "$output" == *"child-b"* ]]
    local last="${lines[${#lines[@]}-1]}"
    [[ "$last" =~ (^|[^0-9])2([^0-9]|$) ]]
}

@test "replace-dep also moves awaiting, failed and cancelled dependents" {
    _old_and_new
    _dependent child-wait awaiting old-job
    _dependent child-fail failed old-job
    _dependent child-cxl cancelled old-job

    run mother replace-dep old-job new-job
    [ "$status" -eq 0 ]
    local id
    for id in child-wait child-fail child-cxl; do
        [ "$(_deps_of "$id")" = '["new-job"]' ]
    done
    assert_job_field child-wait '.state' "awaiting"
    assert_job_field child-fail '.state' "failed"
    assert_job_field child-cxl '.state' "cancelled"
}

@test "replace-dep leaves ready, running and succeeded jobs alone and says so" {
    _old_and_new
    _dependent child-ready ready old-job
    _dependent child-run running old-job
    _dependent child-done succeeded old-job
    _dependent child-q queued old-job

    run mother replace-dep old-job new-job
    [ "$status" -eq 0 ]
    local id line
    for id in child-ready child-run child-done; do
        [ "$(_deps_of "$id")" = '["old-job"]' ]
        [ "$(_n_events "$id" dependency_replaced)" -eq 0 ]
        line=$(printf '%s\n' "$output" | grep -- "$id")
        [[ "$line" == *"not moved"* ]]
    done
    [ "$(_deps_of child-q)" = '["new-job"]' ]
    [ "$(_details old-job job_replaced | jq -c '.moved')" = '["child-q"]' ]
}

@test "replace-dep emits one dependency_replaced per moved job, and a rerun does nothing" {
    _old_and_new
    _dependent child-a queued old-job
    _dependent child-b queued old-job

    run mother replace-dep old-job new-job
    [ "$status" -eq 0 ]
    local id
    for id in child-a child-b; do
        [ "$(_n_events "$id" dependency_replaced)" -eq 1 ]
        [ "$(_details "$id" dependency_replaced | jq -r '.from')" = "old-job" ]
        [ "$(_details "$id" dependency_replaced | jq -r '.to')" = "new-job" ]
        [ "$(_details "$id" dependency_replaced | jq -r '.by')" = "replace-dep" ]
    done

    local before; before=$(_snapshot)
    run mother replace-dep old-job new-job
    [ "$status" -eq 0 ]
    [ "$(_n_events child-a dependency_replaced)" -eq 1 ]
    [ "$(_n_events old-job job_replaced)" -eq 1 ]
    [ "$(_snapshot)" = "$before" ]
}

@test "replace-dep with no dependents still links the jobs (job_replaced with nothing moved)" {
    _old_and_new
    run mother replace-dep old-job new-job
    [ "$status" -eq 0 ]
    assert_job_field old-job '.replaced_by' "new-job"
    [ "$(_details old-job job_replaced | jq -c '.moved')" = '[]' ]
}

@test "replace-dep accepts a failed or a succeeded old job" {
    make_job old-fail failed
    make_job old-done succeeded
    make_job new-job queued
    _dependent child-a queued old-fail
    _dependent child-b queued old-done

    run mother replace-dep old-fail new-job
    [ "$status" -eq 0 ]
    run mother replace-dep old-done new-job
    [ "$status" -eq 0 ]
    [ "$(_deps_of child-a)" = '["new-job"]' ]
    [ "$(_deps_of child-b)" = '["new-job"]' ]
}

# ===========================================================================
# replace-dep: --dry-run
# ===========================================================================

@test "replace-dep --dry-run lists the jobs and changes no file" {
    _old_and_new
    make_job child-a queued '.depends_on = ["old-job"] | .dep_wait = {dep_id: "old-job", status: "blocked", reason: "dep_cancelled"}'
    _dependent child-b failed old-job
    local before; before=$(_snapshot)

    run mother replace-dep old-job new-job --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"child-a"* ]]
    [[ "$output" == *"child-b"* ]]
    [ "$(_snapshot)" = "$before" ]
}

# ===========================================================================
# replace-dep: refusals
# ===========================================================================

@test "replace-dep refuses the same id twice" {
    make_job old-job cancelled
    _dependent child-a queued old-job
    local before; before=$(_snapshot)
    run mother replace-dep old-job old-job
    _assert_refused "$before" "old-job"
}

@test "replace-dep refuses an unknown new id" {
    make_job old-job cancelled
    _dependent child-a queued old-job
    local before; before=$(_snapshot)
    run mother replace-dep old-job ghost-job
    _assert_refused "$before" "ghost-job"
}

@test "replace-dep refuses a failed or cancelled new job" {
    make_job old-job cancelled
    make_job new-fail failed
    make_job new-cxl cancelled
    _dependent child-a queued old-job
    local before; before=$(_snapshot)
    run mother replace-dep old-job new-fail
    _assert_refused "$before" "new-fail"
    run mother replace-dep old-job new-cxl
    _assert_refused "$before" "new-cxl"
}

@test "replace-dep refuses an old job that is still live and says to cancel it first" {
    make_job new-job queued
    local state
    for state in queued ready running awaiting; do
        make_job "old-$state" "$state"
        _dependent "child-$state" queued "old-$state"
        local before; before=$(_snapshot)
        run mother replace-dep "old-$state" new-job
        _assert_refused "$before" "old-$state" "cancel"
    done
}

@test "replace-dep refuses a direct cycle (the new job depends on a job that would be moved)" {
    make_job old-job cancelled
    _dependent child-a queued old-job
    _dependent new-job queued child-a
    local before; before=$(_snapshot)
    run mother replace-dep old-job new-job
    _assert_refused "$before" "child-a"
}

@test "replace-dep refuses a transitive cycle" {
    make_job old-job cancelled
    _dependent child-a queued old-job
    _dependent middle queued child-a
    _dependent new-job queued middle
    local before; before=$(_snapshot)
    run mother replace-dep old-job new-job
    _assert_refused "$before" "cycle"
}

@test "replace-dep refuses an old id with no record that no live job names" {
    make_job new-job queued
    _dependent child-a queued something-else
    local before; before=$(_snapshot)
    run mother replace-dep ghost-job new-job
    _assert_refused "$before" "ghost-job"
}

# ===========================================================================
# replace-dep: archived and missing records
# ===========================================================================

@test "replace-dep works when the old job is archived, and never edits the archived record" {
    _old_and_new
    _archive_job old-job
    local sum; sum=$(shasum < "$ARCHIVE_DIR/2026-09/old-job.json")
    _dependent child-a queued old-job

    run mother replace-dep old-job new-job
    [ "$status" -eq 0 ]
    [ "$(_deps_of child-a)" = '["new-job"]' ]
    [ "$(shasum < "$ARCHIVE_DIR/2026-09/old-job.json")" = "$sum" ]
    assert_job_field new-job '.replaces' "old-job"
    [ ! -e "$JOBS_DIR/old-job.json" ]
}

@test "replace-dep works when the old job has no record at all but dependents still name it" {
    make_job new-job queued
    _dependent child-a queued gone-job

    run mother replace-dep gone-job new-job
    [ "$status" -eq 0 ]
    [ "$(_deps_of child-a)" = '["new-job"]' ]
    [ ! -e "$JOBS_DIR/gone-job.json" ]
}

@test "replace-dep works when the new job is archived, and never edits the archived record" {
    _old_and_new
    jq '.state = "succeeded" | .no_pr = true' "$JOBS_DIR/new-job.json" > "$JOBS_DIR/n.tmp"
    mv "$JOBS_DIR/n.tmp" "$JOBS_DIR/new-job.json"
    _archive_job new-job
    local sum; sum=$(shasum < "$ARCHIVE_DIR/2026-09/new-job.json")
    _dependent child-a queued old-job

    run mother replace-dep old-job new-job
    [ "$status" -eq 0 ]
    [ "$(_deps_of child-a)" = '["new-job"]' ]
    [ "$(shasum < "$ARCHIVE_DIR/2026-09/new-job.json")" = "$sum" ]
    assert_job_field old-job '.replaced_by' "new-job"
}

# ===========================================================================
# after the move
# ===========================================================================

@test "a moved dependent is promoted once the new job's PR merges into its base" {
    export MOTHER_DEP_PR_POLL_INTERVAL=1
    _old_and_new
    _dependent child-a queued old-job
    run _st "_promote_ready"
    assert_job_field child-a '.dep_wait.reason' "dep_cancelled"

    run mother replace-dep old-job new-job
    [ "$status" -eq 0 ]
    run _st "_promote_ready"
    assert_job_field child-a '.state' "queued"
    assert_job_field child-a '.dep_wait.dep_id' "new-job"
    assert_job_field child-a '.dep_wait.reason' "dep_not_finished"

    jq --arg u "$(gh_url 55)" '.state = "succeeded" | .pr_url = $u' "$JOBS_DIR/new-job.json" > "$JOBS_DIR/n.tmp"
    mv "$JOBS_DIR/n.tmp" "$JOBS_DIR/new-job.json"
    gh_fix_pr 55 MERGED main
    sleep 2
    run _st "_promote_ready"
    assert_job_field child-a '.state' "ready"
    assert_event_kind child-a "dependency_satisfied"
}

# ===========================================================================
# mother add --replaces
# ===========================================================================

@test "add --replaces adds the job, moves the dependents and prints only the id on stdout" {
    make_job old-job cancelled
    _dependent child-a queued old-job

    _add --replaces old-job
    [ "$status" -eq 0 ]
    local id="$output"
    [ "${#lines[@]}" -eq 1 ]
    [ -f "$JOBS_DIR/$id.json" ]
    [ "$(_deps_of child-a)" = "[\"$id\"]" ]
    assert_job_field old-job '.replaced_by' "$id"
    assert_job_field "$id" '.replaces' "old-job"
    [ "$(_details child-a dependency_replaced | jq -r '.by')" = "add" ]
    [ "$(_details child-a dependency_replaced | jq -r '.from')" = "old-job" ]
    [ "$(_details old-job job_replaced | jq -r '.to')" = "$id" ]
    [[ "$stderr" == *"child-a"* ]]
}

@test "add --replaces --format json keeps stdout to the id object" {
    make_job old-job cancelled
    _dependent child-a queued old-job

    _add --replaces old-job --format json
    [ "$status" -eq 0 ]
    printf '%s' "$output" | jq -e 'keys == ["id"]' >/dev/null
    local id; id=$(printf '%s' "$output" | jq -r '.id')
    [ "$(_deps_of child-a)" = "[\"$id\"]" ]
}

@test "add --replaces does not copy the old job's dependencies, and warns listing them" {
    make_job old-job cancelled '.depends_on = ["pre-one","pre-two"]'

    _add --replaces old-job
    [ "$status" -eq 0 ]
    [ "$(_deps_of "$output")" = '[]' ]
    [[ "$stderr" == *"pre-one"* ]]
    [[ "$stderr" == *"pre-two"* ]]
}

@test "add --replaces with --depends-on uses exactly those dependencies" {
    make_job old-job cancelled '.depends_on = ["pre-one"]'

    _add --replaces old-job --depends-on pre-two
    [ "$status" -eq 0 ]
    [ "$(_deps_of "$output")" = '["pre-two"]' ]
}

@test "add --replaces works when only dependents remember the old job" {
    _dependent child-a queued gone-job
    _add --replaces gone-job
    [ "$status" -eq 0 ]
    [ "$(_deps_of child-a)" = "[\"$output\"]" ]
}

# `add` refused before writing any job, plan or checklist file.
_assert_add_refused() {
    local before="$1" word="$2"
    [ "$status" -ne 0 ]
    [[ "$stderr" != *"unknown flag"* ]]
    [[ "$stderr" == *"$word"* ]]
    [ "$(_snapshot)" = "$before" ] || { echo "files changed"; return 1; }
}

@test "add --replaces of a still-active job fails before anything is written" {
    make_job old-job running
    _dependent child-a queued old-job
    local before; before=$(_snapshot)
    _add --replaces old-job
    _assert_add_refused "$before" "old-job"
}

@test "add --replaces of an unknown job with no dependents fails before anything is written" {
    local before; before=$(_snapshot)
    _add --replaces ghost-job
    _assert_add_refused "$before" "ghost-job"
}

@test "add --replaces with --depends-on naming the old job fails before anything is written" {
    make_job old-job cancelled
    local before; before=$(_snapshot)
    _add --replaces old-job --depends-on old-job
    _assert_add_refused "$before" "old-job"
}

@test "add --replaces that would create a cycle fails before anything is written" {
    make_job old-job cancelled
    _dependent child-a queued old-job
    local before; before=$(_snapshot)
    _add --replaces old-job --depends-on child-a
    _assert_add_refused "$before" "child-a"
}

# ===========================================================================
# pointers to the replacement
# ===========================================================================

@test "add --depends-on a replaced job warns with the new id and keeps depends_on as given" {
    make_job old-job cancelled '.replaced_by = "new-job"'
    make_job new-job queued '.replaces = "old-job"'

    _add --depends-on old-job
    [ "$status" -eq 0 ]
    [[ "$stderr" == *"new-job"* ]]
    [ "$(_deps_of "$output")" = '["old-job"]' ]
}

# <dep state or "missing"> -> the blocked dependent's status and attention hint
# both point at `mother replace-dep`.
_assert_replace_hint() {
    [ "$1" = "missing" ] || make_job dep-a "$1" '.failure_reason = "x"'
    _dependent child-a queued dep-a
    run _st "_promote_ready"
    assert_job_field child-a '.dep_wait.status' "blocked"

    run mother status child-a
    [ "$status" -eq 0 ]
    [[ "$output" == *"mother replace-dep"* ]]

    run mother status --format json
    [ "$status" -eq 0 ]
    printf '%s' "$output" | jq -e '
        .needs_attention[] | select(.kind == "dependency_blocked" and .job_id == "child-a")
        | .hint | contains("mother replace-dep")' >/dev/null
}

@test "a dependent blocked on a cancelled dependency is told about mother replace-dep" {
    _assert_replace_hint cancelled
}

@test "a dependent blocked on a failed dependency is told about mother replace-dep" {
    _assert_replace_hint failed
}

@test "a dependent blocked on a missing dependency is told about mother replace-dep" {
    _assert_replace_hint missing
}
