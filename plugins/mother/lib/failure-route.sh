#!/usr/bin/env bash
# failure-route.sh — route a failed job by its recorded failure_reason.
#
# Escalating the model tier is the right response to "the worker tried and
# couldn't" — and the wrong one to most other failures (a PR that already
# exists, an unmerged dependency, a wrong --base, an infra hiccup). This lib
# holds the pure reason -> class mapping and the operator-facing hold text;
# `mother route-failure` (bin/mother) applies them.
#
# Classes:
#   reconcile_then_hold  reconcile --auto; if nothing adopted, hold. Never escalate.
#   hold                 hold for the operator immediately (no reconcile, no retry).
#   retry_once           one as-is retry (no tier bump), then hold.
#   backoff              rate limit / overload (429, 529, 503, 5xx): back to `ready` at the
#                        SAME tier after a delay (`.not_before`); hold once it has gone on
#                        too long. Never reconciles, never escalates (lib/backoff.sh).
#   escalate             legacy: reconcile, then escalate if escalation_count < 2.
#
# MOTHER_BACKOFF_ENABLED=0 maps rate_limited / api_overloaded / billing /
# auth_error to `escalate` again (the pre-backoff routing).

# mother_failure_class <reason> [deliverable]
# <deliverable> is the job's `.deliverable` (`local` = a plan whose product lives outside the repo, with no commit,
# push or PR). A local job's work is by design invisible to git, so a failure that says "the worker finished" (the
# local_deliverable_* checks, a nonzero exit after a successful result) or "nothing reached origin" (no_pr_no_push)
# must never reconcile or escalate: a re-run would redo finished local work. Those hold for the operator. Failures
# that mean the worker did NOT finish (a nonzero exit with no result, max_turns, a context overflow, infra errors)
# keep the ordinary policy, which re-runs the job (escalate / retry_once / backoff).
mother_failure_class() {
    if [ "${2:-}" = "local" ]; then
        case "${1:-}" in
            no_pr_no_push|nonzero_exit_after_result|no_commits_on_branch|local_deliverable_*)
                echo "hold"; return 0 ;;
        esac
    fi
    case "${1:-}" in
        rate_limited|api_overloaded|billing|auth_error)
            if [ "${MOTHER_BACKOFF_ENABLED:-1}" = "0" ]; then
                echo "escalate"
            elif [ "$1" = "rate_limited" ] || [ "$1" = "api_overloaded" ]; then
                echo "backoff"
            else
                echo "hold"
            fi ;;
        no_pr_no_push)
            echo "reconcile_then_hold" ;;
        rework_no_new_commit|unpushed_commit|branch_create_failed|checkout_failed|no_checkpoint_restorable|worker_resume_exhausted)
            # A job whose worker was lost and whose work cannot be restored (or keeps being lost) must never
            # be re-run from scratch by an escalation: the operator decides.
            echo "hold" ;;
        worktree_create_failed|base_fetch_failed|runner_died_early|unspecified|"")
            echo "retry_once" ;;
        *)
            echo "escalate" ;;
    esac
}

# mother_failure_hold_question <id> <reason> <sub_reason> <detail-json>
# Renders the operator-facing question text for a held job. Concrete and
# actionable: names the job id and the exact commands.
mother_failure_hold_question() {
    local id="$1" reason="$2" sub="$3" detail="${4:-}"
    [ -n "$detail" ] || detail='{}'
    local branch base work_dir commits unc pr rref rsha la
    branch=$(printf '%s' "$detail" | jq -r '.branch // "?"' 2>/dev/null)
    base=$(printf '%s' "$detail" | jq -r '.base // .base_ref // "?"' 2>/dev/null)
    commits=$(printf '%s' "$detail" | jq -r '.local_commits_ahead_of_base // "unknown"' 2>/dev/null)
    unc=$(printf '%s' "$detail" | jq -r '.uncommitted_files // "unknown"' 2>/dev/null)
    work_dir=$(printf '%s' "$detail" | jq -r '.work_dir // "(see mother status)"' 2>/dev/null)
    pr=$(printf '%s' "$detail" | jq -r '.pr_url // ""' 2>/dev/null)
    rref=$(printf '%s' "$detail" | jq -r '.remote_ref // ""' 2>/dev/null)
    rsha=$(printf '%s' "$detail" | jq -r '.remote_sha_at_start // ""' 2>/dev/null)
    la=$(printf '%s' "$detail" | jq -r '.local_advanced // "unknown"' 2>/dev/null)

    case "$sub" in
        nothing_to_reconcile)
            cat <<EOF
Job $id reported success (or ended) but no PR or pushed branch was found, and 'mother reconcile --auto' found nothing to adopt (failure reason: $reason). Mother is holding it instead of escalating the model tier.
Worktree: $work_dir — local commits ahead of base: $commits, uncommitted files: $unc
Options:
  mother resume $id "<instructions, e.g. commit and push the work in the worktree>"
  mother reconcile $id --pr-url <url>     (if a PR exists that detection missed)
  mother cancel $id
EOF
            ;;
        unmerged_dependency)
            {
                echo "Job $id failed with '$reason' and depends on job(s) whose PRs are not merged yet:"
                printf '%s' "$detail" | jq -r '.dependencies // [] | .[] | "  - \(.job_id): \(.pr_url // "(no PR)") [\(.pr_state // "UNKNOWN")]"' 2>/dev/null
                echo "Mother is holding it instead of escalating (a sequencing problem, not a quality one)."
                echo "Merge the dependencies, then:"
                echo "  mother retry $id"
                echo "  mother resume $id \"<instructions>\""
                echo "  mother cancel $id"
            }
            ;;
        rework_no_new_commit)
            cat <<EOF
Job $id's latest run started with an existing PR (${pr:-none}) / origin ref ${rref:-?}@${rsha:-none} and ended without pushing anything new to it, so Mother refused to call it succeeded. Local branch advanced: $la; uncommitted files: $unc.
Options:
  mother resume $id "commit and push the pending work"
  mother reconcile $id                    (if the PR is already complete)
  mother cancel $id
EOF
            ;;
        unpushed_commit)
            cat <<EOF
Job $id ended with a PR (${pr:-none}) but its final commit is not on the remote branch ${branch:-?}, and one push attempt did not land it, so Mother refused to call it succeeded. Worktree: $work_dir.
Options:
  mother resume $id "push the commit in the worktree (resolve whatever rejected the push)"
  mother reconcile $id                    (only once the final commit is on origin's branch; reconcile re-checks that)
  mother cancel $id
EOF
            ;;
        local_deliverable_touched_repo)
            cat <<EOF
Job $id is a 'deliverable: local' job: its work lives outside the repo, which must be left untouched. The run finished, but the repo was changed: $commits commit(s) ahead of base, $unc uncommitted file(s). Mother is holding it instead of re-running it (a re-run would redo the finished local work).
Worktree: $work_dir
Options:
  mother resume $id "<instructions, e.g. revert the repo changes in the worktree: git checkout . && git clean -fd, and drop any commits>"
  mother cancel $id        (if the local artefacts are fine and the repo changes are not wanted; clean the worktree yourself)
EOF
            ;;
        local_deliverable_no_result|local_deliverable_check_indeterminate|no_pr_no_push|nonzero_exit_after_result)
            cat <<EOF
Job $id is a 'deliverable: local' job (no commit, no push, no PR) and ended '$reason'. Mother is holding it instead of reconciling or escalating, because a re-run would redo local work that may already be finished. Check the artefacts the plan names first.
Worktree: $work_dir
Options:
  mother resume $id "<instructions, e.g. confirm the artefacts exist, finish what is missing, and end with a success result>"
  mother retry $id         (start over from scratch; only if the local work is not finished)
  mother cancel $id
EOF
            ;;
        branch_create_failed|checkout_failed)
            cat <<EOF
Job $id failed during workspace setup ($sub) for branch $branch from base $base. This fails the same way on every retry, so Mother is not retrying or escalating. A common cause is a wrong --base (e.g. the repo default is 'master', not 'origin/main').
Fix: mother cancel $id, then re-add the job with the correct --base.
EOF
            ;;
        no_new_commit)
            cat <<EOF
Job $id's latest run ended ('$reason') without adding a commit past its base, and its branch already has an open pull request. Mother did not adopt that PR as this job's result (it did no work on it) and cannot escalate onto it.
Options:
  mother reconcile $id --pr-url <url>     (if that PR really is this job's result)
  mother resume $id "<instructions>"
  mother cancel $id
EOF
            ;;
        backoff_exhausted)
            # Mother-written only: nothing from the worker's output goes in.
            printf 'Job %s was rate limited for %s minutes (HTTP %s). Options: mother resume %s go (retry now) | mother cancel %s\n' \
                "$id" "$(printf '%s' "$detail" | jq -r '.waited_minutes // "?"' 2>/dev/null)" \
                "$(printf '%s' "$detail" | jq -r '.api_error_status // 429' 2>/dev/null)" "$id" "$id"
            ;;
        billing|auth_error)
            cat <<EOF
Job $id failed with '$reason' (an API billing or credentials problem). Retrying or escalating will not help; Mother is holding it until you fix the account.
Options:
  mother retry $id        (after fixing billing / credentials)
  mother resume $id "<instructions>"
  mother cancel $id
EOF
            ;;
        retry_exhausted)
            cat <<EOF
Job $id failed with '$reason' again after one automatic as-is retry. Mother is holding it rather than looping.
Options:
  mother retry $id
  mother resume $id "<instructions>"
  mother cancel $id
EOF
            ;;
        *)
            cat <<EOF
Job $id failed with '$reason' and Mother is holding it for you.
Options:
  mother retry $id
  mother resume $id "<instructions>"
  mother cancel $id
EOF
            ;;
    esac
}
