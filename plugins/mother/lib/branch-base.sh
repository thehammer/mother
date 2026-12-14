#!/bin/bash
# Fresh-base branch creation for job worktrees.
#
# A new job branch must start from the REMOTE base (origin/<base>) after a
# fetch, never from the main checkout's local branch ref or HEAD (which may be
# stale, dirty, or on an unrelated branch). An existing job branch is used as it
# is on the remote. Nothing here checks out, resets, stashes or fast-forwards
# anything in the main checkout: only `git fetch` and `git worktree add`.
#
# Return codes of mother_branch_worktree_add:
#   0 ok            1 git worktree add failed
#   2 fetch failed  (message on stderr: "could not fetch origin/<ref>")
# On success, sets MOTHER_BRANCH_CREATED (1 = new branch, 0 = existing) and
# MOTHER_BRANCH_BEHIND_BASE (commits the branch is behind origin/<base>; empty
# when not an existing branch or not computable).

# mother_base_name <repo> <base_ref>: bare branch name of the base.
# Strips a leading "origin/". Empty/HEAD resolves origin/HEAD, falling back to main.
mother_base_name() {
    local repo="$1" b="${2:-}" head
    b="${b#origin/}"
    if [ -z "$b" ] || [ "$b" = "HEAD" ]; then
        head=$(git -C "$repo" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null) || head=""
        b="${head#origin/}"
        [ -n "$b" ] || b="main"
    fi
    printf '%s' "$b"
}

# _mbw_has_origin <repo>
_mbw_has_origin() { git -C "$1" remote get-url origin >/dev/null 2>&1; }

# _mbw_fetch <repo> <branch>: 0 fetched, 3 absent on the remote, 2 failed.
_mbw_fetch() {
    local repo="$1" br="$2" rc
    if git -C "$repo" fetch --quiet origin "+refs/heads/$br:refs/remotes/origin/$br" 2>/dev/null; then
        return 0
    fi
    git -C "$repo" ls-remote --exit-code --heads origin "$br" >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 2 ] && return 3
    return 2
}

# mother_branch_worktree_add <repo> <branch> <wt_path> <base_ref>
mother_branch_worktree_add() {
    local repo="$1" branch="$2" wt="$3" base_ref="$4" base rc remote_has=0 local_has=0
    MOTHER_BRANCH_CREATED=0
    MOTHER_BRANCH_BEHIND_BASE=""

    if ! _mbw_has_origin "$repo"; then
        # No remote to be fresh against: legacy behaviour (local refs only).
        if git -C "$repo" rev-parse --verify --quiet "refs/heads/$branch" >/dev/null; then
            git -C "$repo" worktree add "$wt" "$branch" || return 1
        else
            git -C "$repo" worktree add -b "$branch" "$wt" "${base_ref:-HEAD}" || return 1
            MOTHER_BRANCH_CREATED=1
        fi
        return 0
    fi

    base=$(mother_base_name "$repo" "$base_ref")
    _mbw_fetch "$repo" "$base"; rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "mother: could not fetch origin/$base" >&2
        return 2
    fi

    _mbw_fetch "$repo" "$branch"; rc=$?
    case "$rc" in
        0) remote_has=1 ;;
        3) remote_has=0 ;;
        *) echo "mother: could not fetch origin/$branch" >&2; return 2 ;;
    esac
    git -C "$repo" rev-parse --verify --quiet "refs/heads/$branch" >/dev/null && local_has=1

    if [ "$local_has" = 1 ]; then
        if [ "$remote_has" = 1 ] \
            && ! git -C "$repo" merge-base --is-ancestor "refs/remotes/origin/$branch" "refs/heads/$branch" 2>/dev/null \
            && git -C "$repo" merge-base --is-ancestor "refs/heads/$branch" "refs/remotes/origin/$branch" 2>/dev/null; then
            # Local copy is strictly behind the remote: base the worktree on the remote tip
            # (-B only moves this branch ref; fails if it is checked out elsewhere).
            git -C "$repo" worktree add -B "$branch" "$wt" "refs/remotes/origin/$branch" || return 1
        else
            git -C "$repo" worktree add "$wt" "$branch" || return 1
        fi
    elif [ "$remote_has" = 1 ]; then
        git -C "$repo" worktree add --track -b "$branch" "$wt" "refs/remotes/origin/$branch" || return 1
    else
        git -C "$repo" worktree add --no-track -b "$branch" "$wt" "refs/remotes/origin/$base" || return 1
        MOTHER_BRANCH_CREATED=1
        return 0
    fi

    MOTHER_BRANCH_BEHIND_BASE=$(git -C "$wt" rev-list --count "HEAD..refs/remotes/origin/$base" 2>/dev/null) || MOTHER_BRANCH_BEHIND_BASE=""
    return 0
}
