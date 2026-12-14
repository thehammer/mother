#!/usr/bin/env bats
# branch_from_origin_base.bats — a job's branch starts from the REMOTE base.
#
# BUG: mother-run-job created a job branch with `git worktree add -b <branch> <path>
# <base_ref>` after a best-effort (errors swallowed) `git fetch`, and worktree.sh's
# `worktree_create <branch> true` used the main checkout's HEAD. A stale local main,
# a main checkout parked on some unrelated feature branch, or a failed fetch all
# produced a branch that did not start from origin/<base>.
#
# CONTRACT (lib/branch-base.sh, mother_branch_worktree_add <repo> <branch> <wt> <base_ref>):
#   - a NEW branch starts at the freshly fetched tip of origin/<base> (base given as
#     `develop` or `origin/develop`), whatever the main checkout's local branches or HEAD say
#   - the main checkout is never touched: same branch, same HEAD, same working-tree
#     status, same local refs (only `git fetch` and `git worktree add` happen there)
#   - an EXISTING remote branch (follow-up job) starts from origin/<branch> when the
#     local copy is missing or strictly behind it; unpushed local commits are kept
#   - MOTHER_BRANCH_CREATED is 1 for a new branch, 0 for an existing one;
#     MOTHER_BRANCH_BEHIND_BASE is how many commits an existing branch is behind origin/<base>
#   - a failed fetch returns 2, says "could not fetch origin/<base>" on stderr and
#     creates no worktree directory
#   - mother-run-job fails such a job with failure_reason base_fetch_failed
#
# Harness: temp repo with a BARE origin on the local disk (no network), a second clone
# ($OTHER) that plays "someone else pushing to origin" so REPO's remote-tracking refs
# only move when REPO fetches. The helper tests source lib/branch-base.sh; two tests drive
# a real mother-run-job subprocess. gh and claude are stand-ins. No ~/.mother.

bats_require_minimum_version 1.5.0
load 'test_helper'

setup() {
    setup_mother_env
    unset MOTHER_GATES_ENABLED MOTHER_PHI_REPOS MOTHER_JOB_ID BB_PUSH_BRANCH
    export MOTHER_POSTURE_ENABLED=0
    export MOTHER_IDLE_REAP_SECONDS=120
    export MOTHER_RESULT_GRACE_SECONDS=120
    export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.com
    export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.com

    printf '#!/usr/bin/env bash\nexit 0\n' > "$_MOCK_BIN/gh"
    chmod +x "$_MOCK_BIN/gh"

    ORIGIN="$MOTHER_ROOT/origin.git"
    REPO="$MOTHER_ROOT/work/baserepo"
    OTHER="$MOTHER_ROOT/work/other-clone"
    mkdir -p "$REPO"
    git init -q --bare "$ORIGIN"
    (
        cd "$REPO"
        git init -q
        git symbolic-ref HEAD refs/heads/main
        echo "# repo" > README.md
        git add .
        git commit -q -m "init"
        git remote add origin "$ORIGIN"
        git push -q -u origin main
    ) >/dev/null 2>&1

    # shellcheck source=/dev/null
    source "$MOTHER_LIB_DIR/branch-base.sh"
}

teardown() { teardown_mother_env; }

# ---------------------------------------------------------------------------
# Helpers

# _bb_other — a fresh clone of origin to push from (REPO never sees it until it fetches).
_bb_other() {
    rm -rf "$OTHER"
    git clone -q "$ORIGIN" "$OTHER" >/dev/null 2>&1
}

# _bb_origin_commit <branch> <file> [content] — push one commit adding <file> to origin/<branch>
# (the branch is created from origin/main when it does not exist yet), from $OTHER.
_bb_origin_commit() {
    local branch="$1" file="$2" content="${3:-$2}"
    _bb_other
    (
        cd "$OTHER"
        if git rev-parse --verify -q "origin/$branch" >/dev/null; then
            git checkout -q -B "$branch" "origin/$branch"
        else
            git checkout -q -b "$branch" origin/main
        fi
        mkdir -p "$(dirname "$file")"
        echo "$content" > "$file"
        git add "$file"
        git commit -q -m "$branch: $file"
        git push -q origin "$branch"
    ) >/dev/null 2>&1
}

_bb_origin_tip() { git -C "$ORIGIN" rev-parse "refs/heads/$1"; }
_bb_eq() { run printf '%s: expected [%s] got [%s]' "${3:-value}" "$2" "$1"; [ "$1" = "$2" ]; }

# _bb_add <branch> <base_ref> [wt-name] — run the helper in this shell (so its exported
# variables are visible); sets RC, ERR (stderr text) and WT.
_bb_add() {
    WT="$MOTHER_ROOT/work/wt-${3:-$(printf '%s' "$1" | tr '/' '-')}"
    RC=0
    mother_branch_worktree_add "$REPO" "$1" "$WT" "$2" 2>"$MOTHER_ROOT/bb.err" >/dev/null || RC=$?
    ERR=$(cat "$MOTHER_ROOT/bb.err")
}

_bb_head() { git -C "$WT" rev-parse HEAD; }

# ===========================================================================
# 1. A stale local main does not matter
# ===========================================================================

@test "local main behind origin/main: the new branch's merge-base is the origin/main tip" {
    _bb_origin_commit main upstream-1.txt
    _bb_origin_commit main upstream-2.txt
    local tip; tip=$(_bb_origin_tip main)
    local stale; stale=$(git -C "$REPO" rev-parse refs/heads/main)
    [ "$stale" != "$tip" ]                       # the main checkout really is behind
    [ "$(git -C "$REPO" rev-parse origin/main)" != "$tip" ]   # and so is its remote-tracking ref

    _bb_add feature/job-1 origin/main
    [ "$RC" -eq 0 ]
    _bb_eq "$(git -C "$WT" merge-base HEAD "$tip")" "$tip" "merge-base with origin/main tip"
    _bb_eq "$(_bb_head)" "$tip" "new branch HEAD"
    [ -f "$WT/upstream-2.txt" ]
    [ "$(git -C "$WT" rev-parse --abbrev-ref HEAD)" = "feature/job-1" ]
    [ "$MOTHER_BRANCH_CREATED" = "1" ]
    # the local main ref is left exactly where it was
    _bb_eq "$(git -C "$REPO" rev-parse refs/heads/main)" "$stale" "local main ref"
}

@test "a bare base name (main) behaves like origin/main" {
    _bb_origin_commit main upstream-1.txt
    _bb_add feature/job-1 main
    [ "$RC" -eq 0 ]
    _bb_eq "$(_bb_head)" "$(_bb_origin_tip main)" "new branch HEAD"
}

# ===========================================================================
# 2. The main checkout is left alone
# ===========================================================================

@test "main checkout on an unrelated feature branch with uncommitted work: new branch is still based on origin/main and the checkout is untouched" {
    _bb_origin_commit main upstream-1.txt
    local tip; tip=$(_bb_origin_tip main)

    # park the main checkout on an unrelated branch with a commit of its own, a
    # modified tracked file and an untracked file
    (
        cd "$REPO"
        git checkout -q -b feature/unrelated
        echo "unrelated" > unrelated.txt
        git add unrelated.txt
        git commit -q -m "unrelated work"
        echo "dirty edit" >> README.md
        echo "scratch" > untracked-scratch.txt
    ) >/dev/null 2>&1
    local branch_before head_before status_before main_before
    branch_before=$(git -C "$REPO" rev-parse --abbrev-ref HEAD)
    head_before=$(git -C "$REPO" rev-parse HEAD)
    status_before=$(git -C "$REPO" status --porcelain)
    main_before=$(git -C "$REPO" rev-parse refs/heads/main)
    [ "$branch_before" = "feature/unrelated" ]
    [ -n "$status_before" ]

    _bb_add feature/job-2 origin/main
    [ "$RC" -eq 0 ]

    # based on origin/main: not on the unrelated branch, not carrying the dirty edits
    _bb_eq "$(_bb_head)" "$tip" "new branch HEAD"
    ! git -C "$WT" merge-base --is-ancestor "$head_before" HEAD
    [ ! -e "$WT/unrelated.txt" ]
    [ ! -e "$WT/untracked-scratch.txt" ]
    [ "$(cat "$WT/README.md")" = "# repo" ]

    # the main checkout is exactly as it was
    _bb_eq "$(git -C "$REPO" rev-parse --abbrev-ref HEAD)" "$branch_before" "main checkout branch"
    _bb_eq "$(git -C "$REPO" rev-parse HEAD)" "$head_before" "main checkout HEAD"
    _bb_eq "$(git -C "$REPO" status --porcelain)" "$status_before" "main checkout status --porcelain"
    _bb_eq "$(git -C "$REPO" rev-parse refs/heads/main)" "$main_before" "local main ref"
    [ "$(cat "$REPO/untracked-scratch.txt")" = "scratch" ]
    [ "$(tail -1 "$REPO/README.md")" = "dirty edit" ]
}

# ===========================================================================
# 3. Existing branches (follow-up jobs)
# ===========================================================================

@test "follow-up: a stale local copy of the branch (strictly behind origin/<branch>) starts from origin/<branch>" {
    _bb_origin_commit feature/f f1.txt
    git -C "$REPO" fetch -q origin
    git -C "$REPO" branch -q feature/f origin/feature/f      # local copy at the first commit
    local stale; stale=$(git -C "$REPO" rev-parse refs/heads/feature/f)
    _bb_origin_commit feature/f f2.txt                       # remote moves on
    local tip; tip=$(_bb_origin_tip feature/f)
    [ "$tip" != "$stale" ]

    _bb_add feature/f origin/main
    [ "$RC" -eq 0 ]
    _bb_eq "$(_bb_head)" "$tip" "worktree HEAD"
    [ -f "$WT/f2.txt" ]
    [ "$(git -C "$WT" rev-parse --abbrev-ref HEAD)" = "feature/f" ]
    [ "$MOTHER_BRANCH_CREATED" = "0" ]
}

@test "follow-up: a branch with no local copy but present on origin starts from origin/<branch>" {
    _bb_origin_commit feature/g g1.txt
    _bb_origin_commit feature/g g2.txt
    local tip; tip=$(_bb_origin_tip feature/g)
    ! git -C "$REPO" rev-parse --verify -q refs/heads/feature/g >/dev/null

    _bb_add feature/g origin/main
    [ "$RC" -eq 0 ]
    _bb_eq "$(_bb_head)" "$tip" "worktree HEAD"
    [ -f "$WT/g2.txt" ]
    [ "$(git -C "$WT" rev-parse --abbrev-ref HEAD)" = "feature/g" ]
    [ "$MOTHER_BRANCH_CREATED" = "0" ]
}

@test "follow-up: a local branch with unpushed commits keeps them (never reset to origin/<branch>)" {
    _bb_origin_commit feature/h h1.txt
    git -C "$REPO" fetch -q origin
    git -C "$REPO" branch -q feature/h origin/feature/h
    (
        cd "$REPO"
        git checkout -q feature/h
        echo "local only" > local-only.txt
        git add local-only.txt
        git commit -q -m "unpushed"
        git checkout -q main
    ) >/dev/null 2>&1
    local mine; mine=$(git -C "$REPO" rev-parse refs/heads/feature/h)

    _bb_add feature/h origin/main
    [ "$RC" -eq 0 ]
    _bb_eq "$(_bb_head)" "$mine" "worktree HEAD"
    [ -f "$WT/local-only.txt" ]
}

@test "an existing branch that is behind origin/<base> reports how many commits (MOTHER_BRANCH_BEHIND_BASE)" {
    _bb_origin_commit feature/k k1.txt          # branched from main at the init commit
    _bb_origin_commit main upstream-1.txt
    _bb_origin_commit main upstream-2.txt       # main is now 2 commits past the branch point

    _bb_add feature/k origin/main
    [ "$RC" -eq 0 ]
    [ "$MOTHER_BRANCH_CREATED" = "0" ]
    _bb_eq "$MOTHER_BRANCH_BEHIND_BASE" "2" "MOTHER_BRANCH_BEHIND_BASE"
    # reported only: the branch is not rebased
    _bb_eq "$(_bb_head)" "$(_bb_origin_tip feature/k)" "worktree HEAD"
}

@test "an existing branch that is level with origin/<base> reports 0 behind" {
    _bb_origin_commit feature/m m1.txt
    _bb_add feature/m origin/main
    [ "$RC" -eq 0 ]
    _bb_eq "$MOTHER_BRANCH_BEHIND_BASE" "0" "MOTHER_BRANCH_BEHIND_BASE"
}

@test "a brand-new branch is not 'behind' anything" {
    _bb_add feature/new origin/main
    [ "$RC" -eq 0 ]
    [ "$MOTHER_BRANCH_CREATED" = "1" ]
    [ -z "$MOTHER_BRANCH_BEHIND_BASE" ]
}

# ===========================================================================
# 4. A non-main base is honoured
# ===========================================================================

@test "base given as 'develop': the new branch starts from the fresh origin/develop tip, not main" {
    _bb_origin_commit develop dev-1.txt
    git -C "$REPO" fetch -q origin               # REPO knows develop ...
    _bb_origin_commit develop dev-2.txt          # ... but its copy of it is now stale
    local tip; tip=$(_bb_origin_tip develop)
    [ "$(git -C "$REPO" rev-parse origin/develop)" != "$tip" ]

    _bb_add feature/d1 develop
    [ "$RC" -eq 0 ]
    _bb_eq "$(_bb_head)" "$tip" "new branch HEAD"
    [ -f "$WT/dev-2.txt" ]
    [ "$MOTHER_BRANCH_CREATED" = "1" ]
    [ "$(_bb_head)" != "$(_bb_origin_tip main)" ]
}

@test "base given as 'origin/develop': the new branch starts from the fresh origin/develop tip, not main" {
    _bb_origin_commit develop dev-1.txt
    _bb_origin_commit main upstream-1.txt        # main and develop have diverged
    local tip; tip=$(_bb_origin_tip develop)

    _bb_add feature/d2 origin/develop
    [ "$RC" -eq 0 ]
    _bb_eq "$(_bb_head)" "$tip" "new branch HEAD"
    [ -f "$WT/dev-1.txt" ]
    [ ! -e "$WT/upstream-1.txt" ]
}

# ===========================================================================
# 5. A fetch failure stops the job from branching off stale state
# ===========================================================================

@test "fetch failure: returns 2, says 'could not fetch origin/<base>' and creates no worktree" {
    git -C "$REPO" remote set-url origin "$MOTHER_ROOT/does-not-exist.git"

    _bb_add feature/nofetch origin/main
    _bb_eq "$RC" "2" "return code"
    [[ "$ERR" == *"could not fetch origin/main"* ]]
    [ ! -e "$WT" ]
    # nothing half-made in the repo either: no branch, no registered worktree
    ! git -C "$REPO" rev-parse --verify -q refs/heads/feature/nofetch >/dev/null
    [ "$(git -C "$REPO" worktree list --porcelain | grep -c '^worktree ')" = "1" ]
}

@test "fetch failure names the base that was asked for (develop)" {
    git -C "$REPO" remote set-url origin "$MOTHER_ROOT/does-not-exist.git"
    _bb_add feature/nofetch2 origin/develop
    _bb_eq "$RC" "2" "return code"
    [[ "$ERR" == *"could not fetch origin/develop"* ]]
    [ ! -e "$WT" ]
}

@test "a base that does not exist on origin is a fetch failure (rc 2), not a branch from a stale ref" {
    _bb_add feature/nobase origin/no-such-base
    _bb_eq "$RC" "2" "return code"
    [[ "$ERR" == *"could not fetch origin/no-such-base"* ]]
    [ ! -e "$WT" ]
}

# ===========================================================================
# 6. End to end through mother-run-job
# ===========================================================================

_bb_plan() {
    cat > "$1" <<'PLAN'
# Plan

## Context
Do a thing.

## Target
- **Repo:** baserepo

## Acceptance criteria
- It works.

```yaml
suggested_config:
  cody:
    model: sonnet
    effort: medium
    rationale: "x"
  redd:
    model: sonnet
    effort: medium
    rationale: "x"
  marty:
    model: sonnet
    effort: medium
    rationale: "x"
  perri:
    model: sonnet
    effort: medium
    rationale: "x"
no_pr: true
```
PLAN
}

# _bb_job_add <branch> <base> — sets ID
_bb_job_add() {
    _bb_plan "$MOTHER_ROOT/plan.md"
    run mother add --plan-file "$MOTHER_ROOT/plan.md" --repo baserepo \
        --repo-path "$REPO" --branch "$1" --base "$2"
    [ "$status" -eq 0 ]
    ID=$(printf '%s\n' "$output" | tail -1)
    [ -f "$JOBS_DIR/$ID.json" ]
}
_bb_job() { jq -r "$2" "$JOBS_DIR/$1.json"; }
_bb_promote() {
    jq '.state = "ready"' "$JOBS_DIR/$1.json" > "$JOBS_DIR/$1.tmp" && mv "$JOBS_DIR/$1.tmp" "$JOBS_DIR/$1.json"
}

@test "mother-run-job with a stale local main: the job's worktree is built on the fresh origin/main tip" {
    _bb_job_add feature/e2e origin/main
    _bb_origin_commit main upstream-1.txt
    _bb_origin_commit main upstream-2.txt
    local tip; tip=$(_bb_origin_tip main)
    [ "$(git -C "$REPO" rev-parse refs/heads/main)" != "$tip" ]

    # a worker that commits one file and pushes the job branch
    cat > "$_MOCK_BIN/claude" <<'CLAUDE'
#!/usr/bin/env bash
echo "worker" > worker.txt
git add worker.txt
git commit -q -m "worker change"
git push -q origin "HEAD:refs/heads/feature/e2e"
printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"total_cost_usd":0.01,"modelUsage":{}}'
exit 0
CLAUDE
    chmod +x "$_MOCK_BIN/claude"

    _bb_promote "$ID"
    run mother-run-job "$ID"
    run jq -r '.failure_reason // "none"' "$JOBS_DIR/$ID.json"   # "Last output" names the reason on failure
    [ "$output" = "none" ]
    [ "$(_bb_job "$ID" '.state')" = "succeeded" ]

    local wt; wt=$(_bb_job "$ID" '.work_dir')
    [ -d "$wt" ]
    # the worker's one commit sits directly on the fresh origin/main tip
    _bb_eq "$(git -C "$wt" rev-parse HEAD~1)" "$tip" "job branch parent"
    _bb_eq "$(git -C "$wt" merge-base HEAD "$tip")" "$tip" "merge-base with origin/main tip"
    [ -f "$wt/upstream-2.txt" ]
    _bb_eq "$(_bb_job "$ID" '.base_sha')" "$tip" "base_sha"
}

@test "mother-run-job when origin cannot be fetched: the job fails base_fetch_failed and no worktree is created" {
    _bb_job_add feature/e2e-fail origin/main
    local wt
    wt=$(source "$MOTHER_LIB_DIR/worktree.sh" && worktree_path_for_repo "$REPO" feature/e2e-fail)
    [ -n "$wt" ]
    [ ! -e "$wt" ]
    git -C "$REPO" remote set-url origin "$MOTHER_ROOT/does-not-exist.git"

    printf '#!/usr/bin/env bash\ntouch "%s/claude-ran"\nexit 0\n' "$MOTHER_ROOT" > "$_MOCK_BIN/claude"
    chmod +x "$_MOCK_BIN/claude"

    _bb_promote "$ID"
    run mother-run-job "$ID"
    run jq -r '"\(.state)/\(.failure_reason // "none")"' "$JOBS_DIR/$ID.json"
    [ "$output" = "failed/base_fetch_failed" ]
    [ ! -e "$wt" ]
    [ ! -e "$MOTHER_ROOT/claude-ran" ]              # no worker was started
    ! git -C "$REPO" rev-parse --verify -q refs/heads/feature/e2e-fail >/dev/null
}
