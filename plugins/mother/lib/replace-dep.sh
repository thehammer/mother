#!/usr/bin/env bash
# replace-dep.sh — move the dependents of a replaced job to its replacement
# (`mother replace-dep`, `mother add --replaces`). Sourced by bin/mother: needs
# lib/state.sh, and bin/mother's _die and _job_locked. Bash 3.2.
#
# Nothing is matched by branch or title: the operator names both jobs. Dependents
# that already passed their gate (ready, running, succeeded) are never pulled back.

_replace_movable() {
    case "$1" in queued|awaiting|failed|cancelled) return 0 ;; esac
    return 1
}

# Live jobs whose depends_on names <id>, one "<job-id> <state>" line each.
_replace_naming() {
    local f
    for f in "$JOBS_DIR"/*.json; do
        [ -f "$f" ] || continue
        jq -r --arg o "$1" 'select((.depends_on // []) | index([$o]) != null) | "\(.id) \(.state)"' "$f" 2>/dev/null
    done
}

# The movable ones, space separated.
_replace_moving_ids() {
    local id state out=""
    while read -r id state; do
        ! _replace_movable "$state" || out="$out$id "
    done <<< "$(_replace_naming "$1")"
    printf '%s' "$out"
}

# <field> of a job, live or archived; empty when there is none.
_replace_field() {
    local rec
    rec=$(_dep_record "$1")
    [ -z "$rec" ] || jq -r "$2 // empty" "$rec" 2>/dev/null
}

# _replace_check_old <cmd> <old> [new]: the replaced job must be finished, or
# gone while something still refers to it (so a typo is never accepted).
_replace_check_old() {
    local cmd="$1" old="$2" new="${3:-}" state
    case "$old" in
        ""|*[!A-Za-z0-9._-]*) _die "$cmd: not a job id: '$old'" ;;
    esac
    if [ -n "$(_dep_record "$old")" ]; then
        state=$(_replace_field "$old" .state)
        case "$state" in
            cancelled|failed|succeeded) ;;
            *) _die "$cmd: $old is still $state; cancel it first (mother cancel $old)" ;;
        esac
    elif [ -z "$(_replace_naming "$old")" ] && { [ -z "$new" ] || [ "$(_replace_field "$new" .replaces)" != "$old" ]; }; then
        _die "$cmd: no such job: $old (no record, and no live job depends on it)"
    fi
}

# _replace_check_cycle <cmd> <moving-ids> [root-id...]: refuse when a root is, or
# depends (directly or through others) on, a job about to depend on the new one.
_replace_check_cycle() {
    local cmd="$1" moving=" $2 " visited=" " i=0 id rec dep
    shift 2
    local queue
    queue=("$@")
    while [ "$i" -lt "${#queue[@]}" ]; do
        id="${queue[$i]}"; i=$((i + 1))
        case "$visited" in *" $id "*) continue ;; esac
        visited="$visited$id "
        case "$moving" in
            *" $id "*) _die "$cmd: dependency cycle: the replacement is or depends on $id, which would be moved onto it" ;;
        esac
        [ "$i" -le 5000 ] || _die "$cmd: dependency graph too large to check for a cycle"
        rec=$(_dep_record "$id")
        [ -n "$rec" ] || continue
        for dep in $(jq -r '.depends_on // [] | .[]' "$rec" 2>/dev/null); do
            queue+=("$dep")
        done
    done
}

# _replace_one_locked <id> <old> <new> <by>: runs under the job lock, and reads
# the job again there. Returns 3 when it can no longer be moved, 4 when it no
# longer names <old> (another run moved it).
_replace_one_locked() {
    local id="$1" old="$2" new="$3" by="$4" job_file
    job_file=$(_job_path "$id")
    _replace_movable "$(jq -r '.state // ""' "$job_file")" || return 3
    jq -e --arg o "$old" '(.depends_on // []) | index([$o]) != null' "$job_file" >/dev/null || return 4
    _job_update "$id" '
        .depends_on = (reduce (.depends_on[] | if . == $o then $n else . end) as $d
                        ([]; if index([$d]) then . else . + [$d] end))
        | del(.dep_wait)' --arg o "$old" --arg n "$new" || return 1
    _append_event "$id" "dependency_replaced" \
        "$(jq -nc --arg f "$old" --arg t "$new" --arg b "$by" '{from: $f, to: $t, by: $b}')"
}

# _replace_link <old> <new> <moved-json>: record the replacement on whichever of
# the two jobs is still live (archived records are never edited).
_replace_link() {
    local old="$1" new="$2" moved="$3" linked=0
    if _job_exists "$old"; then
        [ "$(jq -r '.replaced_by // ""' "$(_job_path "$old")")" = "$new" ] || linked=1
        [ "$linked" -eq 0 ] || _job_update "$old" '.replaced_by = $n' --arg n "$new" || return 1
        if [ "$linked" -eq 1 ] || [ "$moved" != "[]" ]; then
            _append_event "$old" "job_replaced" \
                "$(jq -nc --arg t "$new" --argjson m "$moved" '{to: $t, moved: $m}')"
        fi
    fi
    if _job_exists "$new" && [ "$(jq -r '.replaces // ""' "$(_job_path "$new")")" != "$old" ]; then
        _job_update "$new" '.replaces = $o' --arg o "$old" || return 1
    fi
}

# _replace_dependents <old> <new> <by> <dry-run 0|1>: validate, then move every
# movable dependent, one job lock at a time. A job that fails to update is named,
# the rest are still moved and the status is 1; running it again finishes.
_replace_dependents() {
    local old="$1" new="$2" by="$3" dry="$4" new_state
    [ "$old" != "$new" ] || _die "$by: old and new are the same job: $old"
    [ -n "$(_dep_record "$new")" ] || _die "$by: no such job: $new"
    new_state=$(_replace_field "$new" .state)
    case "$new_state" in
        failed|cancelled) _die "$by: replacement $new is $new_state" ;;
    esac
    _replace_check_old "$by" "$old" "$new"
    _replace_check_cycle "$by" "$(_replace_moving_ids "$old")" "$new"

    local id state rc count=0 failed="" moved=""
    while read -r id state; do
        [ -n "$id" ] || continue
        rc=0
        if ! _replace_movable "$state"; then
            rc=3
        elif [ "$dry" -eq 0 ]; then
            _job_locked "$id" _replace_one_locked "$id" "$old" "$new" "$by" || rc=$?
        fi
        case "$rc" in
            0) count=$((count + 1)); moved="$moved$id "
               if [ "$dry" -eq 1 ]; then echo "$id: would move ($state) $old -> $new"
               else echo "$id: moved $old -> $new"; fi ;;
            3) echo "$id: already started, not moved ($(jq -r '.state // "?"' "$(_job_path "$id")"))" ;;
            4) ;;
            *) failed="$failed$id "
               echo "mother: $by: could not update $id" >&2 ;;
        esac
    done <<< "$(_replace_naming "$old")"

    if [ "$dry" -eq 1 ]; then
        echo "dry run: $count job(s) would move"
        return 0
    fi
    _replace_link "$old" "$new" "$(printf '%s' "$moved" | jq -Rsc 'split(" ") | map(select(length > 0))')" \
        || { echo "mother: $by: could not record the replacement on $old / $new" >&2; return 1; }
    echo "$count job(s) moved"
    if [ -n "$failed" ]; then
        echo "mother: $by: not moved: ${failed% } (run mother replace-dep $old $new again)" >&2
        return 1
    fi
}

# mother replace-dep <old-id> <new-id> [--dry-run]
cmd_replace_dep() {
    local old="" new="" dry=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run) dry=1; shift ;;
            -*) _die "replace-dep: unknown flag: $1" ;;
            *) if [ -z "$old" ]; then old="$1"
               elif [ -z "$new" ]; then new="$1"
               else _die "replace-dep: unexpected argument: $1"; fi
               shift ;;
        esac
    done
    [ -n "$old" ] && [ -n "$new" ] || _die "usage: mother replace-dep <old-id> <new-id> [--dry-run]"
    case "$new" in *[!A-Za-z0-9._-]*) _die "replace-dep: not a job id: '$new'" ;; esac
    _replace_dependents "$old" "$new" replace-dep "$dry"
}

# --- `mother add` ---

# _replace_preflight <old> <depends-on csv>: everything `add --replaces` can
# refuse, checked before the new job writes anything.
_replace_preflight() {
    local old="$1" deps dep
    _replace_check_old "add: --replaces" "$old"
    deps=$(printf '%s' "$2" | tr ',' ' ')
    for dep in $deps; do
        [ "$dep" != "$old" ] || _die "add: --replaces: --depends-on names the job being replaced ($old)"
    done
    # shellcheck disable=SC2086
    _replace_check_cycle "add: --replaces" "$(_replace_moving_ids "$old")" $deps
}

# _replace_after_add <old> <new> <depends-on csv>: all output on stderr. The job
# already exists, so a failure here only warns (a caller must not add it twice).
_replace_after_add() {
    local old="$1" new="$2" old_deps
    old_deps=$(_replace_field "$old" '((.depends_on // []) | join(", "))')
    if [ -z "$3" ] && [ -n "$old_deps" ]; then
        echo "mother: add: warning: $old depended on $old_deps; that was not copied to $new (no --depends-on given)" >&2
    fi
    if ! ( _replace_dependents "$old" "$new" add 0 ) >&2; then
        echo "mother: add: warning: job $new was added, but moving the dependents of $old did not finish. Finish with: mother replace-dep $old $new" >&2
    fi
}

# _replace_warn_deps <depends-on csv> [replacing]: point out dependencies that
# have themselves been replaced. Changes nothing.
_replace_warn_deps() {
    local dep by
    for dep in $(printf '%s' "$1" | tr ',' ' '); do
        [ "$dep" != "${2:-}" ] || continue
        by=$(_replace_field "$dep" .replaced_by)
        [ -z "$by" ] || echo "mother: add: warning: dependency $dep was replaced by $by" >&2
    done
}
