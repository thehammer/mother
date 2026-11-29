#!/usr/bin/env bats
# attention.bats — the single "needs the operator's attention" list.
#
# Contract under test (lib/attention.sh + its renderers):
#   mother_attention_items   prints a JSON array of
#                            {kind, job_id, repo, branch, reason, since, detail, hint}
#   mother_attention_write   atomically writes that array to $MOTHER_ROOT/attention.json
#   mother status            (no id) queue overview + awaiting + needs-attention
#   mother status --format json   {counts, awaiting, needs_attention}
#   mother status <id>       dependency-wait banner / awaiting-notify line
#   mother list              footer `⚑ N item(s) need attention — run: mother status`
#   statusline               6th cache field ATTENTION, rendered as ⚑N
#   mother-runner --attention-tick   one throttled refresh of attention.json
#   supervisor_outlived      a live supervisor that outlived its non-running job's state past
#                            MOTHER_SUPERVISOR_OUTLIVE_WARN_S (default 600)
#   mother status            default text view lists items newest first and collapses docker_unreachable
#                            teardown stalls and pr_open_stale items into one counted line each;
#                            `mother status --all` renders every item. JSON, attention.json and the
#                            count are never collapsed.
#
# Hard rule: every read path here is local-only. `gh` must never be called —
# the gh stub installed by setup() fails the test if anything invokes it.

load 'test_helper'

setup() {
    setup_mother_env

    # Never touch the operator's real ~/.claude (plugin-cache check) and never
    # fire a real desktop notification.
    export HOME="$MOTHER_ROOT/home"
    mkdir -p "$HOME"
    export MOTHER_NOTIFY_TRANSPORT=none
    # These tests exercise progress flags as needs-attention items (HC-11 gates that behind this switch).
    export MOTHER_PROGRESS_FLAGS_ATTENTION=1
    # `mother ack` refuses workers; the harness may export a job id.
    unset MOTHER_JOB_ID

    # gh tripwire: any invocation records a marker and fails.
    GH_MARKER="$MOTHER_ROOT/gh-was-called"
    cat > "$_MOCK_BIN/gh" <<GH
#!/usr/bin/env bash
echo "\$*" >> "$GH_MARKER"
exit 1
GH
    chmod +x "$_MOCK_BIN/gh"
}

teardown() {
    # Kill only the supervisor stand-ins this test started (by exact pid), never anything by pattern.
    local p
    if [ -n "${SUP_PIDS_FILE:-}" ] && [ -f "$SUP_PIDS_FILE" ]; then
        while read -r p; do [ -n "$p" ] && kill "$p" 2>/dev/null || true; done < "$SUP_PIDS_FILE"
    fi
    teardown_mother_env
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

_source_attention_libs() {
    printf "set -u; source '%s/state.sh'; source '%s/status_line.sh'; source '%s/attention.sh';" "$_LIB_DIR" "$_LIB_DIR" "$_LIB_DIR"
}

# JSON array printed by mother_attention_items.
_items() {
    bash -c "$(_source_attention_libs) mother_attention_items" 2>/dev/null
}

# Number of items of <kind> (optionally for one <job_id>).
# Usage: _kind_count <kind> [job_id]
_kind_count() {
    _items | jq --arg k "$1" --arg j "${2:-}" \
        '[.[] | select(.kind == $k and ($j == "" or .job_id == $j))] | length'
}

# The first item of <kind> for <job_id>, as compact JSON.
_item() {
    _items | jq -c --arg k "$1" --arg j "$2" \
        '[.[] | select(.kind == $k and .job_id == $j)] | .[0] // empty'
}

# ISO-8601 UTC timestamp <seconds> in the past.
_iso_ago() {
    /usr/bin/perl -MPOSIX=strftime -e \
        'print strftime("%Y-%m-%dT%H:%M:%SZ", gmtime(time - $ARGV[0]))' "$1"
}
_days() { echo $(( $1 * 86400 )); }

# Pending-teardown record (schema per the teardown queue contract).
# Usage: _pending <id> <jq-filter>
_pending() {
    local id="$1" extra="${2:-.}"
    jq -n --arg id "$id" \
        '{id: $id, repo: "testrepo", repo_path: "/tmp/nonexistent-repo", branch: ("feature/" + $id),
          work_dir: "", isolation: "worktree", pr_url: null, state: "succeeded", no_pr: false,
          events_path: "", deferrals: 0, stall_deferrals: 0, last_reason: "gh_inconclusive",
          deferred_at: "2026-09-01T00:00:00Z"}' \
        | jq "$extra" > "$TEARDOWN_DIR/$id.json"
}

# Real git repo with one tracked file, for stash fixtures.
_make_stash_repo() {
    local dir="$1"
    git init -q "$dir"
    git -C "$dir" config user.email "test@test.com"
    git -C "$dir" config user.name "Test"
    echo base > "$dir/f.txt"
    git -C "$dir" add f.txt
    git -C "$dir" commit -q -m init
}

# Stash a modification the way Mother's main-dir auto-stash does.
# Usage: _auto_stash <repo_dir> <job_id>
_auto_stash() {
    local dir="$1" id="$2"
    echo "changed by $id" > "$dir/f.txt"
    git -C "$dir" stash push -q -m "mother:auto-stash:$id"
}

# A main-dir job pointed at a real repo.
# Usage: _make_maindir_job <id> <state> <repo_dir>
_make_maindir_job() {
    make_job "$1" "$2" ".isolation = \"main-dir\" | .repo_path = \"$3\""
}

# Text of one `=== <heading> ...===` section of `mother status` output
# (everything up to the next `=== ` heading), from $output.
_section() {
    printf '%s\n' "$output" | awk -v h="$1" 'index($0, h) {f=1; next} /^=== / {f=0} f'
}

_gh_not_called() { [ ! -e "$GH_MARKER" ]; }

# ---------------------------------------------------------------------------
# mother_attention_items — empty state and shape
# ---------------------------------------------------------------------------

@test "with nothing wrong the attention list is an empty JSON array" {
    run bash -c "$(_source_attention_libs) mother_attention_items 2>/dev/null"
    [ "$status" -eq 0 ]
    [ "$(printf '%s' "$output" | jq -c '.')" = "[]" ]
}

@test "every attention item carries kind, job_id, repo, branch, reason, since, detail and hint" {
    _pending "shape-stall" '.stall_deferrals = 31'
    make_job "shape-flag" "failed" '.needs_attention = {reason: "review_me", note: "look at this", since: "2026-09-20T00:00:00Z"}'
    make_job "shape-blocked" "queued" '.dep_wait = {dep_id: "d1", status: "blocked", reason: "dep_failed", checked_at: "2026-09-20T00:00:00Z"}'

    run _items
    [ "$status" -eq 0 ]
    [ "$(printf '%s' "$output" | jq 'length')" -ge 3 ]
    [ "$(printf '%s' "$output" | jq 'all(.[]; has("kind") and has("job_id") and has("repo") and has("branch") and has("reason") and has("since") and has("detail") and has("hint"))')" = "true" ]
}

# ---------------------------------------------------------------------------
# teardown_stalled
# ---------------------------------------------------------------------------

@test "teardown_stalled: a pending teardown past the default cap of 30 is listed" {
    _pending "stall-over" '.last_reason = "gh_inconclusive" | .stall_deferrals = 31'
    [ "$(_kind_count teardown_stalled stall-over)" = "1" ]
    local item; item=$(_item teardown_stalled stall-over)
    [ "$(printf '%s' "$item" | jq -r '.repo')" = "testrepo" ]
    [ "$(printf '%s' "$item" | jq -r '.branch')" = "feature/stall-over" ]
}

@test "teardown_stalled: a pending teardown exactly at the cap of 30 is not yet listed" {
    _pending "stall-at-cap" '.last_reason = "gh_inconclusive" | .stall_deferrals = 30'
    [ "$(_kind_count teardown_stalled stall-at-cap)" = "0" ]
}

@test "teardown_stalled: worktree_probe_failed uses the much lower probe-failed cap of 2" {
    _pending "probe-over" '.last_reason = "worktree_probe_failed" | .stall_deferrals = 3'
    _pending "probe-at-cap" '.last_reason = "worktree_probe_failed" | .stall_deferrals = 2'
    [ "$(_kind_count teardown_stalled probe-over)" = "1" ]
    [ "$(_kind_count teardown_stalled probe-at-cap)" = "0" ]
}

@test "teardown_stalled: MOTHER_TEARDOWN_PROBE_FAILED_MAX_DEFERRALS and MOTHER_TEARDOWN_MAX_DEFERRALS tune the caps" {
    export MOTHER_TEARDOWN_PROBE_FAILED_MAX_DEFERRALS=5 MOTHER_TEARDOWN_MAX_DEFERRALS=3
    _pending "tuned-probe" '.last_reason = "worktree_probe_failed" | .stall_deferrals = 4'
    _pending "tuned-other" '.last_reason = "unsafe_worktree" | .stall_deferrals = 4'
    [ "$(_kind_count teardown_stalled tuned-probe)" = "0" ]
    [ "$(_kind_count teardown_stalled tuned-other)" = "1" ]
}

@test "teardown_stalled: a healthy PR-open wait is never a stall, however long it has waited" {
    _pending "healthy-not-stall" \
        '.last_reason = "pr_open" | .stall_deferrals = 0 | .deferrals = 500
         | .open_pr = {url: "https://github.com/x/y/pull/1", created_at: null, first_seen_open_at: null}'
    [ "$(_kind_count teardown_stalled healthy-not-stall)" = "0" ]
}

# ---------------------------------------------------------------------------
# pr_open_stale
# ---------------------------------------------------------------------------

@test "pr_open_stale: a PR that has been open for 8 days is listed with its URL and age" {
    _pending "stale-8d" \
        ".pr_url = \"https://github.com/x/y/pull/77\" | .last_reason = \"pr_open\"
         | .open_pr = {url: \"https://github.com/x/y/pull/77\", created_at: \"$(_iso_ago $(( $(_days 8) + 3600 )))\", first_seen_open_at: \"$(_iso_ago 3600)\"}"
    [ "$(_kind_count pr_open_stale stale-8d)" = "1" ]
    local item; item=$(_item pr_open_stale stale-8d)
    local detail; detail=$(printf '%s' "$item" | jq -r '.detail | tostring')
    [[ "$detail" == *"https://github.com/x/y/pull/77"* ]]
    [[ "$detail" == *"8"* ]]
}

@test "pr_open_stale: a PR that has been open for 6 days is not listed" {
    _pending "stale-6d" \
        ".last_reason = \"pr_open\"
         | .open_pr = {url: \"https://github.com/x/y/pull/78\", created_at: \"$(_iso_ago $(( $(_days 6) + 3600 )))\", first_seen_open_at: \"$(_iso_ago 3600)\"}"
    [ "$(_kind_count pr_open_stale stale-6d)" = "0" ]
}

@test "pr_open_stale: applies to a live-branch wait (pr_open_live) too" {
    _pending "stale-live" \
        ".last_reason = \"pr_open_live\"
         | .open_pr = {url: \"https://github.com/x/y/pull/79\", created_at: \"$(_iso_ago $(( $(_days 9) )))\", first_seen_open_at: \"$(_iso_ago 3600)\"}"
    [ "$(_kind_count pr_open_stale stale-live)" = "1" ]
}

@test "pr_open_stale: falls back to first_seen_open_at when created_at is unknown" {
    _pending "stale-fallback" \
        ".last_reason = \"pr_open\"
         | .open_pr = {url: \"https://github.com/x/y/pull/80\", created_at: null, first_seen_open_at: \"$(_iso_ago $(( $(_days 8) + 3600 )))\"}"
    _pending "fresh-fallback" \
        ".last_reason = \"pr_open\"
         | .open_pr = {url: \"https://github.com/x/y/pull/81\", created_at: null, first_seen_open_at: \"$(_iso_ago $(( $(_days 1) )))\"}"
    [ "$(_kind_count pr_open_stale stale-fallback)" = "1" ]
    [ "$(_kind_count pr_open_stale fresh-fallback)" = "0" ]
}

@test "pr_open_stale: MOTHER_TEARDOWN_PR_OPEN_ATTENTION_DAYS moves the threshold" {
    export MOTHER_TEARDOWN_PR_OPEN_ATTENTION_DAYS=3
    _pending "stale-tuned" \
        ".last_reason = \"pr_open\"
         | .open_pr = {url: \"https://github.com/x/y/pull/82\", created_at: \"$(_iso_ago $(( $(_days 4) )))\", first_seen_open_at: \"$(_iso_ago 3600)\"}"
    [ "$(_kind_count pr_open_stale stale-tuned)" = "1" ]
}

@test "pr_open_stale: a record that is not in a healthy PR wait is not listed even with an old open_pr" {
    _pending "stale-but-stalled" \
        ".last_reason = \"gh_inconclusive\" | .stall_deferrals = 1
         | .open_pr = {url: \"https://github.com/x/y/pull/83\", created_at: \"$(_iso_ago $(( $(_days 30) )))\", first_seen_open_at: \"$(_iso_ago $(( $(_days 30) )))\"}"
    [ "$(_kind_count pr_open_stale stale-but-stalled)" = "0" ]
}

@test "pr_open_stale: a healthy wait with no recorded PR age is not listed" {
    _pending "stale-unknown-age" '.last_reason = "pr_open"'
    [ "$(_kind_count pr_open_stale stale-unknown-age)" = "0" ]
}

# ---------------------------------------------------------------------------
# dependency_blocked
# ---------------------------------------------------------------------------

@test "dependency_blocked: a queued job blocked on its dependency is listed with force-start and cancel hints" {
    make_job "dep-blocked-job" "queued" \
        '.depends_on = ["dep-1"] | .dep_wait = {dep_id: "dep-1", status: "blocked", reason: "dep_failed", pr_url: null, checked_at: "2026-09-20T00:00:00Z"}'
    [ "$(_kind_count dependency_blocked dep-blocked-job)" = "1" ]
    local item hint
    item=$(_item dependency_blocked dep-blocked-job)
    hint=$(printf '%s' "$item" | jq -r '.hint')
    [[ "$hint" == *"mother force-start dep-blocked-job"* ]]
    [[ "$hint" == *"mother cancel dep-blocked-job"* ]]
}

@test "dependency_blocked: a job that is merely waiting on its dependency is not listed" {
    make_job "dep-waiting-job" "queued" \
        '.depends_on = ["dep-2"] | .dep_wait = {dep_id: "dep-2", status: "wait", reason: "pr_open", pr_url: "https://github.com/x/y/pull/5", checked_at: "2026-09-20T00:00:00Z"}'
    [ "$(_kind_count dependency_blocked dep-waiting-job)" = "0" ]
}

@test "dependency_blocked: only queued jobs count, a stale blocked marker on a ready job is ignored" {
    make_job "dep-stale-marker" "ready" \
        '.dep_wait = {dep_id: "dep-3", status: "blocked", reason: "dep_failed", checked_at: "2026-09-20T00:00:00Z"}'
    [ "$(_kind_count dependency_blocked dep-stale-marker)" = "0" ]
}

# ---------------------------------------------------------------------------
# auto_stash_unrestored
# ---------------------------------------------------------------------------

@test "auto_stash_unrestored: lists a mother auto-stash whose job is no longer active, never lists a running job's stash" {
    local repo="$MOTHER_ROOT/stash-repo"
    _make_stash_repo "$repo"
    _make_maindir_job "stash-run" "running" "$repo"
    _make_maindir_job "stash-done" "succeeded" "$repo"
    _auto_stash "$repo" "stash-run"
    _auto_stash "$repo" "stash-done"

    [ "$(_kind_count auto_stash_unrestored stash-done)" = "1" ]
    [ "$(_kind_count auto_stash_unrestored stash-run)" = "0" ]
}

@test "auto_stash_unrestored: ready and awaiting jobs still own their stash" {
    local repo="$MOTHER_ROOT/stash-repo-active"
    _make_stash_repo "$repo"
    _make_maindir_job "stash-ready" "ready" "$repo"
    _make_maindir_job "stash-await" "awaiting" "$repo"
    _auto_stash "$repo" "stash-ready"
    _auto_stash "$repo" "stash-await"

    [ "$(_kind_count auto_stash_unrestored stash-ready)" = "0" ]
    [ "$(_kind_count auto_stash_unrestored stash-await)" = "0" ]
}

@test "auto_stash_unrestored: a stash whose job record is gone entirely is listed, other stashes are ignored" {
    local repo="$MOTHER_ROOT/stash-repo-gone"
    _make_stash_repo "$repo"
    _make_maindir_job "stash-anchor" "succeeded" "$repo"   # makes the repo discoverable
    _auto_stash "$repo" "stash-vanished"
    echo "operator work" > "$repo/f.txt"
    git -C "$repo" stash push -q -m "my own wip"

    [ "$(_kind_count auto_stash_unrestored stash-vanished)" = "1" ]
    # Only Mother's own auto-stashes are flagged.
    [ "$(_items | jq '[.[] | select(.kind == "auto_stash_unrestored")] | length')" = "1" ]
}

@test "auto_stash_unrestored: the hint points at git stash list and the stash's own index, and nothing is popped" {
    local repo="$MOTHER_ROOT/stash-repo-hint"
    _make_stash_repo "$repo"
    _make_maindir_job "stash-hint-done" "failed" "$repo"
    _auto_stash "$repo" "stash-hint-done"
    _auto_stash "$repo" "stash-hint-newer"   # pushes the first one down to index 1

    local idx
    idx=$(git -C "$repo" stash list | grep -n 'mother:auto-stash:stash-hint-done' | cut -d: -f1)
    idx=$((idx - 1))

    local hint
    hint=$(_item auto_stash_unrestored stash-hint-done | jq -r '.hint')
    # (may be spelled `git -C <repo> stash list`; the sub-commands are the contract)
    [[ "$hint" == *"stash list"* ]]
    [[ "$hint" == *"stash show -p stash@{$idx}"* ]]

    # Read-only: both stashes still stashed, working tree still clean.
    [ "$(git -C "$repo" stash list | wc -l | tr -d ' ')" = "2" ]
    [ -z "$(git -C "$repo" status --porcelain)" ]
}

@test "auto_stash_unrestored: repos of worktree-isolated jobs are not scanned" {
    local repo="$MOTHER_ROOT/stash-repo-wt"
    _make_stash_repo "$repo"
    make_job "stash-wt-job" "succeeded" ".isolation = \"worktree\" | .repo_path = \"$repo\""
    _auto_stash "$repo" "stash-wt-job"

    [ "$(_kind_count auto_stash_unrestored)" = "0" ]
}

@test "auto_stash_unrestored: a main-dir job whose repo_path no longer exists does not break the list" {
    make_job "stash-missing-repo" "succeeded" ".isolation = \"main-dir\" | .repo_path = \"$MOTHER_ROOT/no-such-repo\""
    make_job "still-flagged" "failed" '.needs_attention = {reason: "r", note: "n", since: "2026-09-20T00:00:00Z"}'

    run bash -c "$(_source_attention_libs) mother_attention_items 2>/dev/null"
    [ "$status" -eq 0 ]
    [ "$(printf '%s' "$output" | jq '[.[] | select(.kind == "job_flagged")] | length')" = "1" ]
}

# ---------------------------------------------------------------------------
# job_flagged
# ---------------------------------------------------------------------------

@test "job_flagged: a job carrying a needs_attention object is listed with its reason and since" {
    make_job "flagged-job" "failed" \
        '.needs_attention = {reason: "manual_review", note: "PR touches billing, please eyeball", since: "2026-09-21T09:30:00Z"}'
    [ "$(_kind_count job_flagged flagged-job)" = "1" ]
    local item; item=$(_item job_flagged flagged-job)
    [ "$(printf '%s' "$item" | jq -r '.reason')" = "manual_review" ]
    [ "$(printf '%s' "$item" | jq -r '.since')" = "2026-09-21T09:30:00Z" ]
    [[ "$item" == *"PR touches billing, please eyeball"* ]]
}

@test "job_flagged: jobs without a needs_attention object are not listed" {
    make_job "not-flagged" "failed"
    [ "$(_kind_count job_flagged not-flagged)" = "0" ]
}

# ---------------------------------------------------------------------------
# plugin_cache_stale
# ---------------------------------------------------------------------------

# Register a plugin install at <install_dir> under <plugin_key>.
_register_plugin() {
    local key="$1" install_dir="$2"
    mkdir -p "$HOME/.claude/plugins"
    jq -n --arg k "$key" --arg p "$install_dir" \
        '{version: 2, plugins: {($k): [{scope: "user", installPath: $p}]}}' \
        > "$HOME/.claude/plugins/installed_plugins.json"
}

@test "plugin_cache_stale: an installed copy of the inject hook that differs from the running plugin's is flagged" {
    mkdir -p "$MOTHER_ROOT/cache-stale/hooks"
    echo "# an older hook" > "$MOTHER_ROOT/cache-stale/hooks/mother-inject.sh"
    _register_plugin "mother@testmkt" "$MOTHER_ROOT/cache-stale"

    [ "$(_kind_count plugin_cache_stale)" = "1" ]
}

@test "plugin_cache_stale: an installed copy identical to the running plugin's is not flagged" {
    mkdir -p "$MOTHER_ROOT/cache-fresh/hooks"
    cp "$_PLUGIN_DIR/hooks/mother-inject.sh" "$MOTHER_ROOT/cache-fresh/hooks/mother-inject.sh"
    _register_plugin "mother@testmkt" "$MOTHER_ROOT/cache-fresh"

    [ "$(_kind_count plugin_cache_stale)" = "0" ]
}

@test "plugin_cache_stale: other plugins' installs are ignored" {
    mkdir -p "$MOTHER_ROOT/cache-other/hooks"
    echo "# different" > "$MOTHER_ROOT/cache-other/hooks/mother-inject.sh"
    _register_plugin "hookify@testmkt" "$MOTHER_ROOT/cache-other"

    [ "$(_kind_count plugin_cache_stale)" = "0" ]
}

@test "plugin_cache_stale: a missing installed_plugins.json is skipped silently" {
    [ ! -e "$HOME/.claude/plugins/installed_plugins.json" ]
    run bash -c "$(_source_attention_libs) mother_attention_items"
    [ "$status" -eq 0 ]
    [ "$(printf '%s' "$output" | jq -c '.')" = "[]" ]
}

# ---------------------------------------------------------------------------
# mother_attention_write
# ---------------------------------------------------------------------------

@test "mother_attention_write writes [] to attention.json when nothing needs attention" {
    run bash -c "$(_source_attention_libs) mother_attention_write"
    [ "$status" -eq 0 ]
    [ -f "$MOTHER_ROOT/attention.json" ]
    [ "$(jq -c '.' "$MOTHER_ROOT/attention.json")" = "[]" ]
}

@test "mother_attention_write replaces a previous file with the current items, leaving no temp files behind" {
    printf '%s\n' '[{"kind":"old","job_id":"gone"}]' > "$MOTHER_ROOT/attention.json"
    make_job "write-flagged" "failed" '.needs_attention = {reason: "r", note: "n", since: "2026-09-20T00:00:00Z"}'

    run bash -c "$(_source_attention_libs) mother_attention_write"
    [ "$status" -eq 0 ]
    [ "$(jq 'length' "$MOTHER_ROOT/attention.json")" = "1" ]
    [ "$(jq -r '.[0].kind' "$MOTHER_ROOT/attention.json")" = "job_flagged" ]
    [ "$(jq -r '.[0].job_id' "$MOTHER_ROOT/attention.json")" = "write-flagged" ]
    [ -z "$(find "$MOTHER_ROOT" -maxdepth 1 -name 'attention.json.*' 2>/dev/null)" ]
}

# ---------------------------------------------------------------------------
# No gh, ever
# ---------------------------------------------------------------------------

@test "computing, writing and rendering attention never calls gh" {
    local repo="$MOTHER_ROOT/nogh-repo"
    _make_stash_repo "$repo"
    _make_maindir_job "nogh-done" "succeeded" "$repo"
    _auto_stash "$repo" "nogh-done"
    _pending "nogh-wait" \
        ".last_reason = \"pr_open\" | .pr_url = \"https://github.com/x/y/pull/1\"
         | .open_pr = {url: \"https://github.com/x/y/pull/1\", created_at: \"$(_iso_ago $(( $(_days 20) )))\", first_seen_open_at: null}"
    make_job "nogh-blocked" "queued" \
        '.dep_wait = {dep_id: "d", status: "blocked", reason: "dep_failed", checked_at: "2026-09-20T00:00:00Z"}'
    make_job "nogh-await" "awaiting" '.paused_at = "2026-09-20T00:00:00Z" | .paused_reason = "user" | .question = "q?"'

    run bash -c "$(_source_attention_libs) mother_attention_items; mother_attention_write"
    [ "$status" -eq 0 ]
    run mother status
    [ "$status" -eq 0 ]
    run mother status --format json
    [ "$status" -eq 0 ]
    run mother status "nogh-blocked"
    [ "$status" -eq 0 ]
    run mother list
    [ "$status" -eq 0 ]
    run mother list --format json
    [ "$status" -eq 0 ]
    run bash -c "export MOTHER_ROOT='$MOTHER_ROOT'; source '$_PLUGIN_DIR/statusline/segment.sh'; mother_statusline_refresh '$MOTHER_ROOT/sl-cache'"
    [ "$status" -eq 0 ]

    _gh_not_called
}

# ---------------------------------------------------------------------------
# mother status (no id)
# ---------------------------------------------------------------------------

@test "mother status with no id prints queue counts on one line" {
    make_job "cnt-run-1" "running"
    make_job "cnt-run-2" "running"
    make_job "cnt-queued" "queued"
    make_job "cnt-await" "awaiting" '.paused_at = "2026-09-20T00:00:00Z" | .paused_reason = "user" | .question = "q?"'

    run mother status
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" | grep -Eq '(running[^0-9]*2|2[^0-9]*running)'
    printf '%s\n' "$output" | grep -Eq '(queued[^0-9]*1|1[^0-9]*queued)'
    printf '%s\n' "$output" | grep -Eq '(awaiting[^0-9]*1|1[^0-9]*awaiting)'
}

@test "mother status lists awaiting jobs with id, age, paused_reason and the first 100 chars of the question" {
    local q="0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ-tail-that-must-be-cut"
    make_job "aw-listed" "awaiting" \
        ".paused_at = \"$(_iso_ago 11400)\" | .paused_reason = \"user\" | .question = \"$q\""

    run mother status
    [ "$status" -eq 0 ]
    [[ "$output" == *"=== awaiting operator ==="* ]]
    local section; section=$(_section "=== awaiting operator")
    [[ "$section" == *"aw-listed"* ]]
    [[ "$section" == *"user"* ]]
    # age since paused_at (3h10m ago) — "3h", "3.1h", "3h10m" all acceptable
    [[ "$section" =~ 3(\.[0-9]+)?h ]]
    # first 100 characters shown, the rest cut
    [[ "$section" == *"${q:0:100}"* ]]
    [[ "$section" != *"${q:0:101}"* ]]
}

@test "mother status does not present a quota pause as needing the operator (omitted or tagged auto-resumes)" {
    make_job "aw-quota" "awaiting" \
        ".paused_at = \"$(_iso_ago 600)\" | .paused_reason = \"quota_5h\" | .question = \"paused for quota\""
    make_job "aw-human" "awaiting" \
        ".paused_at = \"$(_iso_ago 600)\" | .paused_reason = \"user\" | .question = \"please decide\""

    run mother status
    [ "$status" -eq 0 ]
    local section; section=$(_section "=== awaiting operator")
    [[ "$section" == *"aw-human"* ]]
    if [[ "$section" == *"aw-quota"* ]]; then
        printf '%s\n' "$section" | grep 'aw-quota' | grep -Fq '(auto-resumes)'
    fi
}

@test "mother status lists needs-attention items with their hints, counted in the heading" {
    make_job "na-blocked" "queued" \
        '.dep_wait = {dep_id: "d", status: "blocked", reason: "dep_failed", checked_at: "2026-09-20T00:00:00Z"}'
    make_job "na-flagged" "failed" \
        '.needs_attention = {reason: "manual_review", note: "check the migration", since: "2026-09-21T00:00:00Z"}'

    run mother status
    [ "$status" -eq 0 ]
    [[ "$output" == *"=== needs attention (2) ==="* ]]
    local section; section=$(_section "=== needs attention")
    [[ "$section" == *"na-blocked"* ]]
    [[ "$section" == *"na-flagged"* ]]
    [[ "$section" == *"mother force-start na-blocked"* ]]
}

@test "mother status says so when nothing needs attention" {
    make_job "calm-job" "succeeded"

    run mother status
    [ "$status" -eq 0 ]
    [[ "$output" == *"(nothing needs attention)"* ]]
}

@test "mother status refreshes attention.json as a side effect" {
    make_job "side-effect-flagged" "failed" \
        '.needs_attention = {reason: "r", note: "n", since: "2026-09-20T00:00:00Z"}'
    [ ! -e "$MOTHER_ROOT/attention.json" ]

    run mother status
    [ "$status" -eq 0 ]
    [ "$(jq 'length' "$MOTHER_ROOT/attention.json")" = "1" ]
    [ "$(jq -r '.[0].job_id' "$MOTHER_ROOT/attention.json")" = "side-effect-flagged" ]
}

@test "mother status --format json with no id returns counts, awaiting and needs_attention" {
    make_job "js-run" "running"
    make_job "js-await" "awaiting" \
        '.paused_at = "2026-09-20T00:00:00Z" | .paused_reason = "user" | .question = "which way?"'
    make_job "js-flagged" "failed" \
        '.needs_attention = {reason: "manual_review", note: "n", since: "2026-09-21T00:00:00Z"}'

    run mother status --format json
    [ "$status" -eq 0 ]
    printf '%s' "$output" | jq -e 'has("counts") and has("awaiting") and has("needs_attention")' >/dev/null
    [ "$(printf '%s' "$output" | jq '.counts.running')" = "1" ]
    [ "$(printf '%s' "$output" | jq '.counts.awaiting')" = "1" ]
    [ "$(printf '%s' "$output" | jq '.awaiting | length')" = "1" ]
    [ "$(printf '%s' "$output" | jq -r '.awaiting | tostring | contains("js-await")')" = "true" ]
    [ "$(printf '%s' "$output" | jq '[.needs_attention[] | select(.kind == "job_flagged" and .job_id == "js-flagged")] | length')" = "1" ]
}

@test "mother status <id> keeps working for a single job" {
    make_job "single-job" "succeeded"
    run mother status "single-job"
    [ "$status" -eq 0 ]
    [[ "$output" == *"single-job"* ]]
}

# ---------------------------------------------------------------------------
# mother status <id> — dependency wait and awaiting notification
# ---------------------------------------------------------------------------

@test "mother status <id> shows a WAITING-ON-DEPENDENCY banner with the dependency's PR" {
    make_job "wait-banner" "queued" \
        '.depends_on = ["dep-x"] | .dep_wait = {dep_id: "dep-x", status: "wait", reason: "pr_open", pr_url: "https://github.com/x/y/pull/7", checked_at: "2026-09-20T00:00:00Z"}'

    run mother status "wait-banner"
    [ "$status" -eq 0 ]
    [[ "$output" == *"⏳ [WAITING-ON-DEPENDENCY] dep-x — pr_open (https://github.com/x/y/pull/7)"* ]]
    [[ "$output" != *"mother force-start wait-banner"* ]]
}

@test "mother status <id> for a blocked dependent adds the force-start and cancel hint" {
    make_job "blocked-banner" "queued" \
        '.depends_on = ["dep-y"] | .dep_wait = {dep_id: "dep-y", status: "blocked", reason: "dep_failed", pr_url: null, checked_at: "2026-09-20T00:00:00Z"}'

    run mother status "blocked-banner"
    [ "$status" -eq 0 ]
    [[ "$output" == *"⏳ [WAITING-ON-DEPENDENCY] dep-y — dep_failed"* ]]
    [[ "$output" == *"mother force-start blocked-banner"* ]]
    [[ "$output" == *"mother cancel blocked-banner"* ]]
}

@test "mother status <id> for a job without dep_wait prints no dependency banner" {
    make_job "no-banner" "queued"
    run mother status "no-banner"
    [ "$status" -eq 0 ]
    [[ "$output" != *"WAITING-ON-DEPENDENCY"* ]]
}

@test "mother status <id> for an awaiting job reports how many times the operator was notified" {
    make_job "notified-await" "awaiting" \
        '.paused_at = "2026-09-27T10:00:00Z" | .paused_reason = "user" | .question = "q?"
         | .awaiting_notify = {episode: "2026-09-27T10:00:00Z", first_seen_at: "2026-09-27T10:00:30Z", count: 2, last_notified_at: "2026-09-28T10:00:31Z"}'

    run mother status "notified-await"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Notified: 2 time(s), last 2026-09-28T10:00:31Z"* ]]
}

# ---------------------------------------------------------------------------
# mother list footer
# ---------------------------------------------------------------------------

@test "mother list ends with an attention footer when attention.json has items" {
    make_job "list-job" "succeeded"
    printf '%s\n' '[{"kind":"job_flagged","job_id":"a"},{"kind":"job_flagged","job_id":"b"}]' > "$MOTHER_ROOT/attention.json"

    run mother list
    [ "$status" -eq 0 ]
    local last="${lines[$((${#lines[@]} - 1))]}"
    [[ "$last" == *"⚑ 2 item(s) need attention — run: mother status"* ]]
}

@test "mother list prints no footer when attention.json is empty" {
    make_job "list-job-empty" "succeeded"
    printf '%s\n' '[]' > "$MOTHER_ROOT/attention.json"

    run mother list
    [ "$status" -eq 0 ]
    [[ "$output" != *"need attention"* ]]
}

@test "mother list prints no footer when attention.json does not exist, and does not compute one itself" {
    make_job "list-job-nofile" "failed" \
        '.needs_attention = {reason: "r", note: "n", since: "2026-09-20T00:00:00Z"}'
    [ ! -e "$MOTHER_ROOT/attention.json" ]

    run mother list
    [ "$status" -eq 0 ]
    [[ "$output" != *"need attention"* ]]
    [ ! -e "$MOTHER_ROOT/attention.json" ]
}

@test "mother list --format json is unchanged by attention items" {
    make_job "list-json" "succeeded"
    printf '%s\n' '[{"kind":"job_flagged","job_id":"a"}]' > "$MOTHER_ROOT/attention.json"

    run mother list --format json
    [ "$status" -eq 0 ]
    printf '%s' "$output" | jq -e 'type == "array"' >/dev/null
    [[ "$output" != *"⚑"* ]]
}

# ---------------------------------------------------------------------------
# Statusline
# ---------------------------------------------------------------------------

# Run a snippet with the statusline segment sourced.
# Usage: _seg <snippet>   (cache path is $SL_CACHE)
_seg() {
    bash -c "export MOTHER_ROOT='$MOTHER_ROOT' MOTHER_STATUSLINE_TTL=99999 MOTHER_STATUSLINE_CACHE='$SL_CACHE'
             source '$_PLUGIN_DIR/statusline/segment.sh'
             $1" 2>/dev/null
}

@test "statusline refresh writes six fields, the last being the attention count" {
    SL_CACHE="$MOTHER_ROOT/sl-cache"
    make_job "sl-run" "running"
    make_job "sl-queued" "queued"
    printf '%s\n' '[{"kind":"k","job_id":"a"},{"kind":"k","job_id":"b"},{"kind":"k","job_id":"c"}]' > "$MOTHER_ROOT/attention.json"

    _seg "mother_statusline_refresh '$SL_CACHE'"
    [ "$(tr -d '\n' < "$SL_CACHE")" = "1:1:0:0:0:3" ]
}

@test "statusline refresh reports zero attention when attention.json is missing, empty or unreadable" {
    SL_CACHE="$MOTHER_ROOT/sl-cache"
    make_job "sl-run" "running"

    _seg "mother_statusline_refresh '$SL_CACHE'"
    [ "$(tr -d '\n' < "$SL_CACHE")" = "1:0:0:0:0:0" ]

    printf '%s\n' '[]' > "$MOTHER_ROOT/attention.json"
    _seg "mother_statusline_refresh '$SL_CACHE'"
    [ "$(tr -d '\n' < "$SL_CACHE")" = "1:0:0:0:0:0" ]

    printf '%s\n' 'this is not json' > "$MOTHER_ROOT/attention.json"
    _seg "mother_statusline_refresh '$SL_CACHE'"
    [ "$(tr -d '\n' < "$SL_CACHE")" = "1:0:0:0:0:0" ]
}

@test "statusline segment renders ⚑N when there are attention items" {
    SL_CACHE="$MOTHER_ROOT/sl-cache"
    printf '%s\n' '0:0:0:0:0:3' > "$SL_CACHE"

    run _seg "mother_segment"
    [ "$status" -eq 0 ]
    [[ "$output" == *"⚑3"* ]]
}

@test "statusline segment renders nothing when every count including attention is zero" {
    SL_CACHE="$MOTHER_ROOT/sl-cache"
    printf '%s\n' '0:0:0:0:0:0' > "$SL_CACHE"

    run _seg "mother_segment"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "statusline segment still renders an old 5-field cache, treating attention as zero" {
    SL_CACHE="$MOTHER_ROOT/sl-cache"
    printf '%s\n' '2:1:0:0:0' > "$SL_CACHE"

    run _seg "mother_segment"
    [ "$status" -eq 0 ]
    [[ "$output" == *"▶2"* ]]
    [[ "$output" == *"⏸1"* ]]
    [[ "$output" != *"⚑"* ]]
}

# ---------------------------------------------------------------------------
# mother-runner --attention-tick
# ---------------------------------------------------------------------------

@test "mother-runner --attention-tick writes attention.json" {
    export MOTHER_ATTENTION_INTERVAL=0
    make_job "tick-flagged" "failed" \
        '.needs_attention = {reason: "r", note: "n", since: "2026-09-20T00:00:00Z"}'

    run mother-runner --attention-tick
    [ "$status" -eq 0 ]
    [ -f "$MOTHER_ROOT/attention.json" ]
    [ "$(jq -r '.[0].job_id' "$MOTHER_ROOT/attention.json")" = "tick-flagged" ]
}

@test "mother-runner --attention-tick is throttled by MOTHER_ATTENTION_INTERVAL" {
    make_job "tick-throttle" "failed" \
        '.needs_attention = {reason: "r", note: "n", since: "2026-09-20T00:00:00Z"}'

    # First tick: no marker yet, so it fires.
    MOTHER_ATTENTION_INTERVAL=3600 run mother-runner --attention-tick
    [ "$status" -eq 0 ]
    [ -f "$MOTHER_ROOT/attention.json" ]

    # Second tick inside the interval: does nothing.
    rm -f "$MOTHER_ROOT/attention.json"
    MOTHER_ATTENTION_INTERVAL=3600 run mother-runner --attention-tick
    [ "$status" -eq 0 ]
    [ ! -e "$MOTHER_ROOT/attention.json" ]

    # Interval 0: always fires.
    MOTHER_ATTENTION_INTERVAL=0 run mother-runner --attention-tick
    [ "$status" -eq 0 ]
    [ -f "$MOTHER_ROOT/attention.json" ]
}

@test "mother-runner --attention-tick never calls gh" {
    export MOTHER_ATTENTION_INTERVAL=0
    _pending "tick-gh-wait" \
        ".last_reason = \"pr_open\" | .pr_url = \"https://github.com/x/y/pull/1\"
         | .open_pr = {url: \"https://github.com/x/y/pull/1\", created_at: \"$(_iso_ago $(( $(_days 20) )))\", first_seen_open_at: null}"

    run mother-runner --attention-tick
    [ "$status" -eq 0 ]
    _gh_not_called
}

# ---------------------------------------------------------------------------
# Typed attention reasons (job_attention) and `mother ack`
# ---------------------------------------------------------------------------

T1="2026-10-01T10:00:00Z"
T2="2026-10-02T11:00:00Z"

# Raise a typed reason on a job. Usage: _raise <id> <reason> <since> [state]
_raise() {
    make_job "$1" "${4:-running}" \
        ".attention = [{reason: \"$2\", since: \"$3\"}]"
}

_events_of() {
    [ -f "$EVENTS_DIR/$1.jsonl" ] || return 0
    jq -c --arg k "$2" 'select(.kind == $k)' "$EVENTS_DIR/$1.jsonl"
}
_event_count() { _events_of "$1" "$2" | grep -c . || true; }

_needs() { mother status --format json | jq -c '.needs_attention'; }

# Unacked count as shown by the `mother status` heading.
_status_count() {
    mother status | sed -n 's/.*=== needs attention (\([0-9]*\)) ===.*/\1/p'
}

@test "typed attention: a job's attention[] entry is listed as a job_attention item with detail and hint" {
    _raise j gates_incomplete "$T1"

    run mother status --format json
    [ "$status" -eq 0 ]
    local item
    item=$(printf '%s' "$output" | jq -c '[.needs_attention[] | select(.kind == "job_attention")] | .[0]')
    [ "$(echo "$item" | jq -r .job_id)" = "j" ]
    [ "$(echo "$item" | jq -r .reason)" = "gates_incomplete" ]
    [ "$(echo "$item" | jq -r .since)" = "$T1" ]
    [ "$(echo "$item" | jq -c .detail)" = "{\"acked\":false,\"since\":\"$T1\"}" ]
    [ "$(echo "$item" | jq -r .hint)" = "mother status j" ]
}

@test "typed attention: list and status <id> JSON expose attention_reasons, [] when none" {
    _raise j gates_incomplete "$T1"
    make_job "calm" "running"

    run mother list --format json
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq -c '.[] | select(.id=="j") | .attention_reasons')" = "[{\"reason\":\"gates_incomplete\",\"since\":\"$T1\",\"acked\":false}]" ]
    [ "$(echo "$output" | jq -c '.[] | select(.id=="calm") | .attention_reasons')" = "[]" ]

    run mother status j --format json
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq -c '.job.attention_reasons')" = "[{\"reason\":\"gates_incomplete\",\"since\":\"$T1\",\"acked\":false}]" ]

    run mother status calm --format json
    [ "$(echo "$output" | jq -c '.job.attention_reasons')" = "[]" ]
}

@test "typed attention: progress file flags are unioned with the job's own attention" {
    _raise j gates_incomplete "$T1"
    mkdir -p "$MOTHER_ROOT/progress"
    echo "{\"flags\":[{\"reason\":\"burn_ahead\",\"since\":\"$T2\"}]}" > "$MOTHER_ROOT/progress/j.json"

    run mother status j --format json
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq -c '[.job.attention_reasons[].reason] | sort')" = '["burn_ahead","gates_incomplete"]' ]
    [ "$(_items | jq '[.[] | select(.kind=="job_attention")] | length')" = "2" ]
}

@test "typed attention: a missing progress file is fine and a progress-only flag still counts" {
    make_job "j" "running"
    run mother status j --format json
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq -c '.job.attention_reasons')" = "[]" ]

    mkdir -p "$MOTHER_ROOT/progress"
    echo "{\"flags\":[{\"reason\":\"progress_stalled\",\"since\":\"$T1\"}]}" > "$MOTHER_ROOT/progress/j.json"
    [ "$(_kind_count job_attention j)" = "1" ]
}

@test "typed attention: reasons outside the closed list are ignored" {
    make_job "j" "running" ".attention = [{reason: \"made_up\", since: \"$T1\"}]"
    mkdir -p "$MOTHER_ROOT/progress"
    echo "{\"flags\":[{\"reason\":\"also_made_up\",\"since\":\"$T1\"}]}" > "$MOTHER_ROOT/progress/j.json"

    [ "$(_kind_count job_attention)" = "0" ]
    run mother status j --format json
    [ "$(echo "$output" | jq -c '.job.attention_reasons')" = "[]" ]
}

@test "typed attention: each of the four closed reasons is accepted" {
    local r n=0
    for r in progress_stalled burn_ahead gates_incomplete decision_awaiting; do
        n=$((n + 1))
        _raise "j$n" "$r" "$T1"
    done
    [ "$(_kind_count job_attention)" = "4" ]
}

@test "ack: acknowledges a raised reason and records the ack outside the job JSON" {
    _raise j gates_incomplete "$T1"
    local before; before=$(cat "$JOBS_DIR/j.json")

    run mother ack j gates_incomplete
    [ "$status" -eq 0 ]

    [ "$(jq -c '.gates_incomplete | {since, src: .source, hasat: (.at | type)}' "$MOTHER_ROOT/acks/j.json")" = "{\"since\":\"$T1\",\"src\":\"cli\",\"hasat\":\"string\"}" ]
    [ "$(cat "$JOBS_DIR/j.json")" = "$before" ]
    [ "$(_items | jq -r '.[] | select(.kind=="job_attention") | .detail.acked')" = "true" ]
    run mother status j --format json
    [ "$(echo "$output" | jq -r '.job.attention_reasons[0].acked')" = "true" ]
}

@test "ack: emits an attention_acked event with the reason and source" {
    _raise j gates_incomplete "$T1"
    run mother ack j gates_incomplete
    [ "$status" -eq 0 ]
    [ "$(_event_count j attention_acked)" -eq 1 ]
    [ "$(_events_of j attention_acked | jq -c '.detail | {reason, source}')" = '{"reason":"gates_incomplete","source":"cli"}' ]
}

@test "ack: --source is recorded in the acks file and event" {
    _raise j burn_ahead "$T1"
    run mother ack j burn_ahead --source nostromo_app
    [ "$status" -eq 0 ]
    [ "$(jq -r '.burn_ahead.source' "$MOTHER_ROOT/acks/j.json")" = "nostromo_app" ]
    [ "$(_events_of j attention_acked | jq -r '.detail.source')" = "nostromo_app" ]
}

@test "ack: an unknown --source is refused" {
    _raise j burn_ahead "$T1"
    run mother ack j burn_ahead --source carrier_pigeon
    [ "$status" -ne 0 ]
    [ ! -e "$MOTHER_ROOT/acks/j.json" ]
}

@test "ack: acking one reason leaves other reasons on the job unacked and keeps earlier acks" {
    make_job "j" "running" ".attention = [{reason:\"gates_incomplete\",since:\"$T1\"},{reason:\"burn_ahead\",since:\"$T1\"}]"
    run mother ack j gates_incomplete
    [ "$status" -eq 0 ]
    run mother ack j burn_ahead
    [ "$status" -eq 0 ]
    [ "$(jq -c 'keys' "$MOTHER_ROOT/acks/j.json")" = '["burn_ahead","gates_incomplete"]' ]
}

@test "ack: lowers the unacked count in status, list footer and statusline, and renders (acked)" {
    SL_CACHE="$MOTHER_ROOT/sl-cache"
    _raise j gates_incomplete "$T1"
    _raise k burn_ahead "$T1"
    mother status >/dev/null     # refreshes attention.json
    [ "$(_status_count)" = "2" ]

    run mother ack j gates_incomplete
    [ "$status" -eq 0 ]

    [ "$(_status_count)" = "1" ]
    run mother status
    [[ "$output" == *"(acked)"* ]]
    local section; section=$(_section "=== needs attention")
    [ "$(echo "$section" | grep -c '(acked)')" = "1" ]
    [[ "$(echo "$section" | grep '(acked)')" == *"j"* ]]

    run mother list
    [[ "$output" == *"⚑ 1 item(s) need attention"* ]]

    _seg "mother_statusline_refresh '$SL_CACHE'"
    [ "$(tr -d '\n' < "$SL_CACHE" | awk -F: '{print $6}')" = "1" ]
}

@test "ack: acknowledging every item removes the footer and the nothing-to-see count reads 0" {
    _raise j gates_incomplete "$T1"
    mother status >/dev/null
    run mother ack j gates_incomplete
    [ "$status" -eq 0 ]
    [ "$(_status_count)" = "0" ]
    run mother list
    [[ "$output" != *"need attention"* ]]
}

@test "ack lapses when the condition returns with a new since" {
    _raise j gates_incomplete "$T1"
    run mother ack j gates_incomplete
    [ "$status" -eq 0 ]
    [ "$(_items | jq -r '.[] | select(.kind=="job_attention") | .detail.acked')" = "true" ]

    _edit_attention() { jq ".attention[0].since = \"$T2\"" "$JOBS_DIR/j.json" > "$JOBS_DIR/j.json.e" && mv "$JOBS_DIR/j.json.e" "$JOBS_DIR/j.json"; }
    _edit_attention

    [ "$(_items | jq -r '.[] | select(.kind=="job_attention") | .detail.acked')" = "false" ]
    run mother status j --format json
    [ "$(echo "$output" | jq -c '.job.attention_reasons')" = "[{\"reason\":\"gates_incomplete\",\"since\":\"$T2\",\"acked\":false}]" ]
}

@test "ack: refuses a reason that is not currently raised, naming the job state, and writes nothing" {
    make_job "j" "running"
    run mother ack j gates_incomplete
    [ "$status" -eq 1 ]
    [[ "$output" == *"is in state"* ]]
    [ ! -e "$MOTHER_ROOT/acks/j.json" ]
}

@test "ack: a not-raised reason leaves an existing acks file untouched" {
    _raise j gates_incomplete "$T1"
    run mother ack j gates_incomplete
    local before; before=$(cat "$MOTHER_ROOT/acks/j.json")
    run mother ack j burn_ahead
    [ "$status" -eq 1 ]
    [ "$(cat "$MOTHER_ROOT/acks/j.json")" = "$before" ]
}

@test "ack: an unknown reason is refused" {
    _raise j gates_incomplete "$T1"
    run mother ack j not_a_reason
    [ "$status" -eq 1 ]
    [ ! -e "$MOTHER_ROOT/acks/j.json" ]
}

@test "ack: an unknown job is refused" {
    run mother ack nope gates_incomplete
    [ "$status" -ne 0 ]
}

@test "ack: a worker (MOTHER_JOB_ID set) may not acknowledge" {
    _raise j gates_incomplete "$T1"
    MOTHER_JOB_ID=x run mother ack j gates_incomplete
    [ "$status" -ne 0 ]
    [ ! -e "$MOTHER_ROOT/acks/j.json" ]
    [ "$(_event_count j attention_acked)" -eq 0 ]
}

@test "ack: never calls gh" {
    _raise j gates_incomplete "$T1"
    run mother ack j gates_incomplete
    [ "$status" -eq 0 ]
    _gh_not_called
}

# ---------------------------------------------------------------------------
# supervisor_outlived
# ---------------------------------------------------------------------------

# A live supervisor stand-in (a process whose command line contains mother-run-job) registered in
# runner/children for <job>. Sets SPID.
_fake_supervisor() {
    local jid="$1" real_ps i=0
    SUP_PIDS_FILE="$MOTHER_ROOT/sup-pids"
    mkdir -p "$MOTHER_ROOT/sup"
    if [ ! -x "$MOTHER_ROOT/sup/mother-run-job" ]; then
        printf '#!/usr/bin/env bash\nwhile :; do sleep 0.2; done\n' > "$MOTHER_ROOT/sup/mother-run-job"
        chmod +x "$MOTHER_ROOT/sup/mother-run-job"
    fi
    "$MOTHER_ROOT/sup/mother-run-job" >/dev/null 2>&1 3>&- &
    SPID=$!
    echo "$SPID" >> "$SUP_PIDS_FILE"
    real_ps=$(PATH=/bin:/usr/bin command -v ps)
    while [[ "$("$real_ps" -o command= -p "$SPID" 2>/dev/null)" != *mother-run-job* ]] && [ "$i" -lt 50 ]; do
        sleep 0.1; i=$((i + 1))
    done
    mkdir -p "$RUNNER_DIR/children"
    jq -nc --argjson p "$SPID" --arg j "$jid" '{pid:$p, job_id:$j, started_at:"2026-09-01T00:00:00Z"}' \
        > "$RUNNER_DIR/children/$SPID.json"
}

@test "supervisor_outlived: a ready job whose supervisor is still alive past the threshold is listed with pid, state and age" {
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=600
    _fake_supervisor so-ready
    make_job so-ready ready ".resumed_at = \"$(_iso_ago 1200)\""
    [ "$(_kind_count supervisor_outlived so-ready)" = "1" ]
    local item; item=$(_item supervisor_outlived so-ready)
    [ "$(jq -r '.detail.supervisor_pid' <<<"$item")" = "$SPID" ]
    [ "$(jq -r '.detail.job_state' <<<"$item")" = "ready" ]
    jq -e '(.detail.outlived_s | type) == "number" and .detail.outlived_s >= 1199 and .detail.outlived_s < 1400' <<<"$item" >/dev/null
    [ "$(jq -r '.hint' <<<"$item")" = "mother status so-ready" ]
    [ "$(jq -r '.job_id' <<<"$item")" = "so-ready" ]
    [ -n "$(jq -r '.reason' <<<"$item")" ]
    [[ "$(jq -r '.since' <<<"$item")" == 20* ]]
}

@test "supervisor_outlived: below the threshold nothing is raised" {
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=600
    _fake_supervisor so-young
    make_job so-young ready ".resumed_at = \"$(_iso_ago 60)\""
    [ "$(_kind_count supervisor_outlived so-young)" = "0" ]
}

@test "supervisor_outlived: MOTHER_SUPERVISOR_OUTLIVE_WARN_S moves the threshold" {
    _fake_supervisor so-tuned
    make_job so-tuned ready ".resumed_at = \"$(_iso_ago 1200)\""
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=1800
    [ "$(_kind_count supervisor_outlived so-tuned)" = "0" ]
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=100
    [ "$(_kind_count supervisor_outlived so-tuned)" = "1" ]
}

@test "supervisor_outlived: the default threshold is ten minutes" {
    unset MOTHER_SUPERVISOR_OUTLIVE_WARN_S
    _fake_supervisor so-dflt-a
    _fake_supervisor so-dflt-b
    make_job so-dflt-a ready ".resumed_at = \"$(_iso_ago 420)\""
    make_job so-dflt-b ready ".resumed_at = \"$(_iso_ago 900)\""
    [ "$(_kind_count supervisor_outlived so-dflt-a)" = "0" ]
    [ "$(_kind_count supervisor_outlived so-dflt-b)" = "1" ]
}

@test "supervisor_outlived: a running job with a live supervisor is never raised, however old" {
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=1
    _fake_supervisor so-running
    make_job so-running running ".started_at = \"$(_iso_ago 7200)\" | .resumed_at = \"$(_iso_ago 7200)\""
    [ "$(_kind_count supervisor_outlived so-running)" = "0" ]
}

@test "supervisor_outlived: a ready job with no live supervisor is not raised" {
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=1
    make_job so-none ready ".resumed_at = \"$(_iso_ago 7200)\""
    [ "$(_kind_count supervisor_outlived so-none)" = "0" ]
}

@test "supervisor_outlived: a children entry whose pid is gone is not a supervisor" {
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=1
    _fake_supervisor so-dead
    kill "$SPID"; wait "$SPID" 2>/dev/null || true
    make_job so-dead ready ".resumed_at = \"$(_iso_ago 7200)\""
    [ "$(_kind_count supervisor_outlived so-dead)" = "0" ]
}

@test "supervisor_outlived: awaiting and finished jobs are measured from their own state timestamp" {
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=600
    _fake_supervisor so-await
    make_job so-await awaiting ".paused_at = \"$(_iso_ago 1500)\" | .question = \"q?\""
    _fake_supervisor so-done
    make_job so-done succeeded ".finished_at = \"$(_iso_ago 1500)\""
    [ "$(jq -r '.detail.job_state' <<<"$(_item supervisor_outlived so-await)")" = "awaiting" ]
    [ "$(jq -r '.detail.job_state' <<<"$(_item supervisor_outlived so-done)")" = "succeeded" ]
}

@test "supervisor_outlived: shows in mother status (text and JSON) and counts toward the footer" {
    export MOTHER_SUPERVISOR_OUTLIVE_WARN_S=600
    _fake_supervisor so-cli
    make_job so-cli ready ".resumed_at = \"$(_iso_ago 1200)\""
    run mother status
    [ "$status" -eq 0 ]
    local section; section=$(_section "=== needs attention")
    [[ "$section" == *"[supervisor_outlived] so-cli"* ]]
    [[ "$section" == *"mother status so-cli"* ]]
    run mother status --format json
    [ "$(jq '[.needs_attention[] | select(.kind == "supervisor_outlived")] | length' <<<"$output")" = "1" ]
    run mother list
    [[ "$output" == *"⚑ 1 item(s) need attention"* ]]
}

# ---------------------------------------------------------------------------
# text rendering: newest first, collapsed noise, --all
# ---------------------------------------------------------------------------

# Render a hand-built items array through the library's text renderer.
_render() {   # <items json> [--all]
    local items="$1"; shift
    bash -c "$(_source_attention_libs) mother_attention_render_text \"\$@\"" _ "$items" "$@"
}

_flag_item() {   # <job id> <since>
    jq -nc --arg j "$1" --arg s "$2" '{kind: "job_flagged", job_id: $j, repo: "r", branch: "b", reason: ("flag " + $j), since: $s, detail: {}, hint: ("hint " + $j)}'
}
_docker_item() {   # <job id> [reason]
    jq -nc --arg j "$1" --arg r "${2:-docker_unreachable}" '{kind: "teardown_stalled", job_id: $j, repo: "r", branch: "b", reason: $r, since: "2026-11-01T00:00:00Z", detail: {}, hint: "mother teardowns"}'
}
_stale_item() {   # <job id> <age days>
    jq -nc --arg j "$1" --argjson a "$2" '{kind: "pr_open_stale", job_id: $j, repo: "r", branch: "b", reason: "pr_open", since: "2026-10-01T00:00:00Z", detail: {pr_url: ("https://github.com/x/y/pull/" + $j), age_days: $a}, hint: "PR open"}'
}

@test "attention text: items are listed newest first by since, whatever order the list is in" {
    local items
    items=$(jq -sc '.' <(_flag_item old 2026-11-01T00:00:00Z) <(_flag_item newest 2026-11-20T00:00:00Z) <(_flag_item mid 2026-11-10T00:00:00Z))
    run _render "$items"
    [ "$status" -eq 0 ]
    local order; order=$(grep -o '\[job_flagged\] [a-z]*' <<<"$output" | awk '{print $2}' | paste -sd, -)
    [ "$order" = "newest,mid,old" ]
}

@test "attention text: --all lists every item in list order, uncollapsed" {
    local items
    items=$(jq -sc '.' <(_flag_item old 2026-11-01T00:00:00Z) <(_docker_item dk-1) <(_stale_item st-1 9) <(_flag_item newest 2026-11-20T00:00:00Z))
    run _render "$items" --all
    [ "$status" -eq 0 ]
    local order; order=$(grep -o '^  \[[a-z_]*\] [A-Za-z0-9-]*' <<<"$output" | awk '{print $2}' | paste -sd, -)
    [ "$order" = "old,dk-1,st-1,newest" ]
    [[ "$output" != *"waiting on Docker"* ]]
    [[ "$output" != *"PRs open more than"* ]]
}

@test "attention text: docker_unreachable teardown stalls collapse into one counted line, with the true count in the heading" {
    local items
    items=$(jq -sc '.' <(_docker_item dk-1) <(_docker_item dk-2) <(_docker_item dk-3) <(_docker_item dk-4 docker_unreachable_timeout) <(_docker_item dk-5) <(_flag_item real 2026-11-20T00:00:00Z))
    run _render "$items"
    [ "$status" -eq 0 ]
    [[ "$output" == *"=== needs attention (6) ==="* ]]
    [ "$(grep -c 'waiting on Docker' <<<"$output")" = "1" ]
    [[ "$output" == *"[teardown_stalled] 5 teardowns waiting on Docker"* ]]
    [[ "$output" == *"mother teardowns"* ]]
    [[ "$output" != *"dk-1"* && "$output" != *"dk-4"* ]]
    [[ "$output" == *"[job_flagged] real"* ]]
}

@test "attention text: other teardown stalls are not collapsed" {
    local items
    items=$(jq -sc '.' <(_docker_item dk-1) <(_docker_item unsafe-1 unsafe_worktree) <(_docker_item probe-1 worktree_probe_failed))
    run _render "$items"
    [[ "$output" == *"[teardown_stalled] unsafe-1"* ]]
    [[ "$output" == *"[teardown_stalled] probe-1"* ]]
    [[ "$output" != *"dk-1 "* ]]
}

@test "attention text: pr_open_stale items collapse into one line with the count and the oldest age" {
    local items
    items=$(jq -sc '.' <(_stale_item st-1 8) <(_stale_item st-2 20) <(_stale_item st-3 12) <(_flag_item real 2026-11-20T00:00:00Z))
    run _render "$items"
    [ "$status" -eq 0 ]
    [[ "$output" == *"=== needs attention (4) ==="* ]]
    [ "$(grep -c 'PRs open more than' <<<"$output")" = "1" ]
    [[ "$output" == *"[pr_open_stale] 3 PRs open more than 7 days (oldest 20 d)"* ]]
    [[ "$output" == *"mother status --all"* ]]
    [[ "$output" != *"st-1"* && "$output" != *"st-2"* && "$output" != *"st-3"* ]]
}

@test "attention text: the pr_open_stale line follows MOTHER_TEARDOWN_PR_OPEN_ATTENTION_DAYS" {
    export MOTHER_TEARDOWN_PR_OPEN_ATTENTION_DAYS=3
    run _render "$(jq -sc '.' <(_stale_item st-1 5) <(_stale_item st-2 4))"
    [[ "$output" == *"2 PRs open more than 3 days (oldest 5 d)"* ]]
}

@test "attention text: acked items still do not count in the heading, and no collapse line appears when there is nothing to collapse" {
    run _render "$(jq -sc '.' <(_flag_item a 2026-11-01T00:00:00Z))"
    [[ "$output" == *"=== needs attention (1) ==="* ]]
    [[ "$output" != *"waiting on Docker"* && "$output" != *"PRs open more than"* ]]
    run _render '[]'
    [[ "$output" == *"(nothing needs attention)"* ]]
}

@test "mother status collapses 5 docker-stalled teardowns to one line; --all lists all five; JSON and attention.json keep all five" {
    local i
    for i in 1 2 3 4 5; do
        _pending "dkr-$i" '.last_reason = "docker_unreachable" | .stall_deferrals = 31'
    done
    make_job "real-1" "failed" '.needs_attention = {reason: "manual_review", note: "look", since: "2026-11-20T00:00:00Z"}'

    run mother status
    [ "$status" -eq 0 ]
    [[ "$output" == *"=== needs attention (6) ==="* ]]
    local section; section=$(_section "=== needs attention")
    [[ "$section" == *"5 teardowns waiting on Docker"* ]]
    [[ "$section" == *"real-1"* ]]
    [ "$(grep -c 'dkr-' <<<"$section")" = "0" ]
    [ "$(grep -c '^  \[teardown_stalled\]' <<<"$section")" = "1" ]

    run mother status --all
    [ "$status" -eq 0 ]
    [[ "$output" == *"=== needs attention (6) ==="* ]]
    section=$(_section "=== needs attention")
    [ "$(grep -c '^  \[teardown_stalled\] dkr-' <<<"$section")" = "5" ]
    [[ "$section" != *"waiting on Docker"* ]]

    run mother status --format json
    [ "$status" -eq 0 ]
    [ "$(jq '.needs_attention | length' <<<"$output")" = "6" ]
    [ "$(jq '[.needs_attention[] | select(.kind == "teardown_stalled")] | length' <<<"$output")" = "5" ]
    [ "$(jq 'length' "$MOTHER_ROOT/attention.json")" = "6" ]
    [ "$(jq '[.[] | select(.kind == "teardown_stalled")] | length' "$MOTHER_ROOT/attention.json")" = "5" ]
    run mother list
    [[ "$output" == *"⚑ 6 item(s) need attention"* ]]
}

@test "mother status collapses stale PR waits to one line naming the oldest; --all lists each" {
    local d
    for d in 8 20 12; do
        _pending "stale-$d" \
            ".last_reason = \"pr_open\" | .open_pr = {url: \"https://github.com/x/y/pull/$d\", created_at: \"$(_iso_ago $(( $(_days "$d") + 3600 )))\", first_seen_open_at: null}"
    done
    run mother status
    local section; section=$(_section "=== needs attention")
    [[ "$output" == *"=== needs attention (3) ==="* ]]
    [[ "$section" == *"3 PRs open more than 7 days (oldest 20 d)"* ]]
    [ "$(grep -c 'stale-' <<<"$section")" = "0" ]
    run mother status --all
    section=$(_section "=== needs attention")
    [ "$(grep -c '^  \[pr_open_stale\] stale-' <<<"$section")" = "3" ]
    run mother status --format json
    [ "$(jq '[.needs_attention[] | select(.kind == "pr_open_stale")] | length' <<<"$output")" = "3" ]
}

@test "mother status default view lists real items newest first" {
    make_job "nf-old" "failed" '.needs_attention = {reason: "r", note: "n", since: "2026-11-01T00:00:00Z"}'
    make_job "nf-new" "failed" '.needs_attention = {reason: "r", note: "n", since: "2026-11-25T00:00:00Z"}'
    make_job "nf-mid" "failed" '.needs_attention = {reason: "r", note: "n", since: "2026-11-10T00:00:00Z"}'
    run mother status
    local order; order=$(_section "=== needs attention" | grep -o '^  \[job_flagged\] nf-[a-z]*' | awk '{print $2}' | paste -sd, -)
    [ "$order" = "nf-new,nf-mid,nf-old" ]
}
