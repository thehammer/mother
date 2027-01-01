# attention.sh — the single "needs the operator's attention" list.
#
# Sourced by bin/mother (and, through it, mother-runner's refresh tick). Does
# not set shell options; inherits `set -u` from the caller.
#
# One producer (mother_attention_items), three renderers: `mother status`
# (no id), the `mother list` footer, and the statusline's ATTENTION count
# (via $MOTHER_ROOT/attention.json, written by mother_attention_write).
#
# HARD RULE: this library reads only local state — $JOBS_DIR, $TEARDOWN_DIR
# and local `git`. It NEVER calls `gh`, because it runs on the status /
# statusline hot path. Anything needing GitHub data (a PR's creation date, a
# dependency PR's merge state) is computed by the hourly teardown sweep or the
# dependency poller and stored in the state files this reads.
#
# Item shape: {kind, job_id, repo, branch, reason, since, detail, hint}.
#
# Typed attention reasons (kind `job_attention`). A closed list — clients count
# and badge them without parsing text: progress_stalled, burn_ahead,
# gates_incomplete, decision_awaiting. A condition is the union of the job's
# own `.attention[]` ({reason, since}, job-owned) and
# $MOTHER_ROOT/progress/<id>.json `.flags[]` (progress-owned; file may be
# absent). Acknowledgement lives OUTSIDE job JSON, in
# $MOTHER_ROOT/acks/<id>.json = {"<reason>": {since, at, source}}, because job
# JSON writes are unlocked read-modify-write. An ack applies only while its
# `since` equals the condition's current `since`; a condition that clears and
# returns gets a new `since`, so the ack lapses on its own. Acked items stay
# listed (detail.acked == true) but do not count toward the ⚑N totals.
#
# `needs_attention` job-field contract (producer-agnostic): any job JSON in
# $JOBS_DIR carrying `needs_attention: {reason, note, since}` is rendered as a
# `job_flagged` item. Whoever holds a job for the operator (a failure
# classifier, a future producer) sets the field; this library only renders it.

: "${MOTHER_TEARDOWN_MAX_DEFERRALS:=30}"
: "${MOTHER_TEARDOWN_PROBE_FAILED_MAX_DEFERRALS:=2}"
: "${MOTHER_TEARDOWN_PR_OPEN_ATTENTION_DAYS:=7}"

MOTHER_ATTENTION_REASONS="progress_stalled burn_ahead gates_incomplete decision_awaiting"

_ATTENTION_PLUGIN_UPDATE_CMD='claude plugin update mother@thehammer-mother'

# --- sources (each prints zero or more compact JSON objects, one per line) ---

_attention_teardown_items() {
    local f
    for f in "$TEARDOWN_DIR"/*.json; do
        [ -f "$f" ] || continue
        jq -c \
            --argjson cap "${MOTHER_TEARDOWN_MAX_DEFERRALS:-30}" \
            --argjson probe_cap "${MOTHER_TEARDOWN_PROBE_FAILED_MAX_DEFERRALS:-2}" \
            --argjson stale_days "${MOTHER_TEARDOWN_PR_OPEN_ATTENTION_DAYS:-7}" \
            --argjson now "$(date +%s)" '
            def epoch: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
            (.last_reason // "") as $reason
            | ($reason == "pr_open" or $reason == "pr_open_live") as $healthy
            | (if $reason == "worktree_probe_failed" then $probe_cap else $cap end) as $limit
            | if (($healthy | not) and ((.stall_deferrals // 0) > $limit)) then
                {kind: "teardown_stalled", job_id: .id, repo: (.repo // ""), branch: (.branch // ""),
                 reason: $reason, since: (.deferred_at // ""),
                 detail: {stall_deferrals: (.stall_deferrals // 0), deferrals: (.deferrals // 0),
                          cap: $limit, work_dir: (.work_dir // ""), pr_url: (.pr_url // ""),
                          docker_pending: (.docker_pending // false),
                          worktree_removed: (.worktree_removed // false)},
                 hint: ("mother teardowns  (pending teardown is stalled: " + $reason + ")"
                        + (if $reason == "unsafe_worktree" and (.work_dir // "") != ""
                           then " — inspect " + .work_dir + " for unpushed/uncommitted work" else "" end)
                        + (if (.docker_pending // false) == true
                           then (if (.worktree_removed // false) == true then " — worktree already removed; " else " — " end)
                                + "Docker resources are still pending (is Docker running?)"
                           else "" end))}
              elif $healthy then
                ((.open_pr.created_at // .open_pr.first_seen_open_at // "") as $since
                 | if $since != "" then
                     ((($now - ($since | try epoch catch $now)) / 86400) | floor) as $age
                     | if $age > $stale_days then
                         {kind: "pr_open_stale", job_id: .id, repo: (.repo // ""), branch: (.branch // ""),
                          reason: $reason, since: $since,
                          detail: {pr_url: (.open_pr.url // .pr_url // ""), age_days: $age},
                          hint: ("PR open " + ($age | tostring) + " days — merge or close "
                                 + (.open_pr.url // .pr_url // "it") + " so its worktree can be torn down")}
                       else empty end
                   else empty end)
              else empty end' "$f" 2>/dev/null
    done
}

# Residue directories a teardown could not remove (root-owned files left by a
# container, say). One item per record whose directory still exists; the hint
# carries the suggested manual command. Mother never runs it (and never sudo).
_attention_residue_items() {
    local f
    for f in "$RESIDUE_DIR"/*.json; do
        [ -f "$f" ] || continue
        local path; path=$(jq -r '.path // ""' "$f" 2>/dev/null)
        [ -n "$path" ] && [ -d "$path" ] || continue
        jq -c '{kind: "teardown_residue", job_id: .id, repo: (.repo // ""), branch: (.branch // ""),
                reason: "residue_not_removable", since: (.since // ""),
                detail: {path: .path, sub: (.sub // "")},
                hint: ("could not remove " + .path + " — run: " + .command)}' "$f" 2>/dev/null
    done
}

# Dispatch is paused while the volume holding the next job's repo is below
# MOTHER_MIN_FREE_GB; mother-runner writes $RUNNER_DIR/low-disk.json while that
# holds and removes it when space recovers.
_attention_low_disk_items() {
    local f="$RUNNER_DIR/low-disk.json"
    [ -f "$f" ] || return 0
    jq -c '
        def gb: (. / 1048576 * 10 | round) as $t | "\(($t / 10 | floor)).\($t % 10)";
        (.cargo_targets_kb | type == "number") as $cargo
        | {kind: "low_disk", job_id: "", repo: "", branch: "",
           reason: ("Low disk: " + (.free_gb | tostring) + " GB free, dispatch paused"
                    + (if $cargo then "; Rust build dirs " + (.cargo_targets_kb | gb)
                                      + " GB (" + ((.cargo_in_use_kb // 0) | gb) + " GB in use)" else "" end)),
           since: (.since // ""),
           detail: {free_gb: .free_gb, threshold_gb: .threshold_gb, path: (.path // ""), repo_path: (.repo_path // "")},
           hint: ("free space (mother gc, empty caches); dispatch resumes automatically above "
                  + (.threshold_gb | tostring) + " GB — running jobs are not affected"
                  + (if $cargo then "; `mother gc` reclaims idle worktree target/ dirs automatically" else "" end))}' "$f" 2>/dev/null
}

# drain_stuck (info): a drain that has been on for more than MOTHER_DRAIN_STUCK_S (default 3600), or a
# drain flag that cannot be read (corrupt: its age is unknown, so say so instead of staying silent).
_attention_drain_items() {
    local f="$RUNNER_DIR/drain.json" t
    [ -f "$f" ] || return 0
    t=$(jq -r '(.since // "") | sub("\\.[0-9]+Z$"; "Z") | try fromdateiso8601 catch empty' "$f" 2>/dev/null)
    if [ -z "$t" ]; then
        # First-seen time lives beside the flag (the corrupt file cannot hold it) so it stays stable across reads.
        local seen="$f.unreadable-since" since
        since=$(cat "$seen" 2>/dev/null)
        if [ -z "$since" ]; then
            since=$(date -u +%Y-%m-%dT%H:%M:%SZ); printf '%s\n' "$since" > "$seen" 2>/dev/null || true
        fi
        jq -nc --arg since "$since" '
            {kind: "drain_stuck", job_id: "", repo: "", branch: "",
             reason: "drain flag unreadable: dispatch is drained but its age is unknown",
             since: $since, detail: {level: "info", unreadable: true},
             hint: "inspect the runner drain.json; `mother undrain` removes it and resumes dispatch"}'
        return 0
    fi
    rm -f "$f.unreadable-since" 2>/dev/null
    jq -c --argjson now "$(date +%s)" --argjson lim "${MOTHER_DRAIN_STUCK_S:-3600}" --argjson t "$t" '
        select(($now - $t) > $lim)
        | {kind: "drain_stuck", job_id: "", repo: "", branch: "",
           reason: ("dispatch has been draining for " + ((($now - $t) / 60) | floor | tostring) + " min"
                    + (if (.reason // "") != "" then " (" + .reason + ")" else "" end)),
           since: .since, detail: {level: "info"},
           hint: "no new job starts while draining; `mother undrain` resumes dispatch (or finish `mother upgrade`)"}' "$f" 2>/dev/null
}

# runner_stalled: the runner's main loop has been in one step longer than MOTHER_RUNNER_STALL_SECS past that
# step's own bound (lib/runner_loop.sh). Computed live from the loop marker, so it clears the moment the loop
# moves; the stall watchdog refreshes attention.json on both edges (the loop that normally does is stuck).
_attention_runner_loop_items() {
    type mother_runner_loop_read >/dev/null 2>&1 || return 0
    local now; now=$(date +%s)
    mother_runner_loop_read "$now"
    [ "$RL_STATE" = stalled ] || return 0
    jq -nc --arg phase "$RL_PHASE" --argjson age "$RL_PHASE_AGE" --argjson since "$((now - RL_PHASE_AGE))" \
        --arg diag "$(_rl_diagnostics)" --argjson pid "$RL_PID" '
        {kind: "runner_stalled", job_id: "", repo: "", branch: "",
         reason: ("runner loop stalled in " + $phase + " for " + (($age / 60) | floor | tostring)
                  + " min: no job is promoted, started, resumed or escalated"),
         since: ($since | todate),
         detail: {phase: $phase, stalled_s: $age, runner_pid: $pid,
                  diagnostics: (if $diag == "" then null else $diag end)},
         hint: ("mother status; read " + (if $diag == "" then "the stall-*.txt bundle in the runner dir" else $diag end)
                + "; restart the runner: mother upgrade, or mother daemon stop && mother daemon start")}'
}

_attention_job_items() {
    local f
    for f in "$JOBS_DIR"/*.json; do
        [ -f "$f" ] || continue
        jq -c '
            (select(.state == "queued" and (.dep_wait.status // "") == "blocked")
             | {kind: "dependency_blocked", job_id: .id, repo: (.repo // ""), branch: (.branch // ""),
                reason: (.dep_wait.message // .dep_wait.reason // ""), since: (.dep_wait.checked_at // ""),
                detail: {dep_id: (.dep_wait.dep_id // ""), pr_url: (.dep_wait.pr_url // "")},
                hint: ((if (.dep_wait.reason // "") | IN("dep_cancelled", "dep_failed", "dep_missing")
                        then "mother replace-dep " + (.dep_wait.dep_id // "") + " <new-id>  (use a replacement)  or  "
                        else "" end)
                       + "mother force-start " + .id + " --ignore-deps  (release it anyway)  or  mother cancel " + .id)}),
            (select(.needs_attention != null and (.needs_attention | type) == "object")
             | {kind: "job_flagged", job_id: .id, repo: (.repo // ""), branch: (.branch // ""),
                reason: (.needs_attention.reason // ""), since: (.needs_attention.since // ""),
                detail: {note: (.needs_attention.note // "")},
                hint: ("mother status " + .id)})' "$f" 2>/dev/null
    done
}

# --- typed attention reasons ---

# _attention_read_json <file> <default> — compact JSON of <file>, or <default>
# when it is missing or unparseable.
_attention_read_json() {
    jq -c '.' "$1" 2>/dev/null || printf '%s' "$2"
}

# mother_attention_reasons_json <id> — print [{reason, since, acked}] for the
# job: the closed-list union of job `.attention[]` and progress `.flags[]`,
# one entry per reason (job-owned wins), with `acked` resolved from the acks
# file. The one place that union is computed (list, status, attention list).
mother_attention_reasons_json() {
    local id="$1" job prog acks
    job=$(_attention_read_json "$(_job_path "$id")" '{}')
    prog=$(_attention_read_json "$MOTHER_ROOT/progress/$id.json" '{}')
    acks=$(_attention_read_json "$MOTHER_ROOT/acks/$id.json" '{}')
    jq -nc --argjson job "$job" --argjson prog "$prog" --argjson acks "$acks" \
        --arg allowed "$MOTHER_ATTENTION_REASONS" '
        ($allowed | split(" ")) as $ok
        | ([($job.attention // [])[]?, ($prog.flags // [])[]?]
           | map(select(type == "object" and (.reason | type) == "string" and (.reason as $r | $ok | index($r)))))
        | reduce .[] as $c ([]; if any(.[]; .reason == $c.reason) then . else . + [$c] end)
        | map(.reason as $r | (.since // "") as $s
              | {reason: $r, since: $s,
                 acked: ((($acks | objects | .[$r]?) // null) as $a
                         | ($a | type) == "object" and ($a.since // null) == $s)})' 2>/dev/null \
        || echo '[]'
}

_attention_reason_items() {
    local f id
    for f in "$JOBS_DIR"/*.json; do
        [ -f "$f" ] || continue
        id=$(basename "$f" .json)
        # Progress-owned flags stay out of the needs-attention list unless
        # MOTHER_PROGRESS_FLAGS_ATTENTION=1 (they remain in status/list/JSON).
        mother_attention_reasons_json "$id" | jq -c --arg id "$id" \
            --arg pf "${MOTHER_PROGRESS_FLAGS_ATTENTION:-0}" \
            --arg repo "$(jq -r '.repo // ""' "$f" 2>/dev/null)" \
            --arg branch "$(jq -r '.branch // ""' "$f" 2>/dev/null)" '
            .[] | select($pf == "1" or (.reason != "progress_stalled" and .reason != "burn_ahead"))
            | {kind: "job_attention", job_id: $id, repo: $repo, branch: $branch,
                   reason: .reason, since: .since,
                   detail: {acked: .acked, since: .since},
                   hint: ("mother status " + $id)}' 2>/dev/null
    done
}

# A job whose adherence review has been spawned more than
# MOTHER_ADHERENCE_LOOP_THRESHOLD (default 5) times in the last hour is almost
# certainly looping (see the 1532-review incident) — whatever the cause. Reads
# only the job's local events file; the cheap grep pre-filter keeps the common
# no-adherence-events case to one grep per job.
_attention_adherence_loop_items() {
    local f id events_file
    for f in "$JOBS_DIR"/*.json; do
        [ -f "$f" ] || continue
        id=$(basename "$f" .json)
        events_file=$(_events_path "$id")
        [ -f "$events_file" ] || continue
        grep -F '"adherence_review_spawned"' "$events_file" 2>/dev/null \
            | jq -cs --arg id "$id" \
                --arg repo "$(jq -r '.repo // ""' "$f" 2>/dev/null)" \
                --arg branch "$(jq -r '.branch // ""' "$f" 2>/dev/null)" \
                --argjson threshold "${MOTHER_ADHERENCE_LOOP_THRESHOLD:-5}" \
                --argjson now "$(date +%s)" '
                def epoch: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
                [ .[] | select(.kind == "adherence_review_spawned")
                      | select((try (.ts | epoch) catch 0) > ($now - 3600)) ] as $recent
                | if ($recent | length) > $threshold then
                    {kind: "adherence_loop", job_id: $id, repo: $repo, branch: $branch,
                     reason: ("adherence review ran " + ($recent | length | tostring) + " times in the last hour"),
                     since: $recent[0].ts,
                     detail: {runs_last_hour: ($recent | length)},
                     hint: ("mother status " + $id + "  (the review is likely looping; MOTHER_ADHERENCE_ENABLED=0 stops all reviews)")}
                  else empty end' 2>/dev/null
    done
}

# Auto-stash entries (`mother:auto-stash:<id>`, written by mother-run-job when
# it stashes an operator's dirty main-dir tree) whose owning job is no longer
# active. Display only — never pops or drops anything.
_attention_stash_items() {
    local f repo repos
    repos=$(for f in "$JOBS_DIR"/*.json; do
                [ -f "$f" ] || continue
                jq -r 'select(.isolation == "main-dir") | .repo_path // empty' "$f" 2>/dev/null
            done | sort -u)
    [ -n "$repos" ] || return 0

    while IFS= read -r repo; do
        [ -n "$repo" ] && [ -d "$repo" ] || continue
        git -C "$repo" stash list --format='%gd%x09%gs' 2>/dev/null \
            | while IFS=$'\t' read -r ref subject; do
                case "$subject" in *mother:auto-stash:*) ;; *) continue ;; esac
                local sid="${subject##*mother:auto-stash:}"
                sid="${sid%% *}"
                [ -n "$sid" ] || continue
                local sstate=""
                [ -f "$(_job_path "$sid")" ] && sstate=$(jq -r '.state // ""' "$(_job_path "$sid")" 2>/dev/null)
                case "$sstate" in running|ready|awaiting) continue ;; esac
                jq -nc --arg id "$sid" --arg repo "$repo" --arg ref "$ref" --arg st "${sstate:-unknown}" '
                    {kind: "auto_stash_unrestored", job_id: $id, repo: ($repo | split("/") | last),
                     branch: "", reason: "auto_stash_unrestored", since: "",
                     detail: {repo_path: $repo, stash: $ref, job_state: $st},
                     hint: ("git -C " + $repo + " stash list   then   git -C " + $repo
                            + " stash show -p " + $ref + "   (Mother never pops it for you)")}'
            done
    done <<EOF
$repos
EOF
}

# The plugin cache can lag the repo by months (a 0.1.0 cache installed in
# April kept serving a stale hook). Compare the one cached file whose
# staleness still matters — the UserPromptSubmit hook script.
_attention_plugin_cache_items() {
    local manifest="${HOME:-}/.claude/plugins/installed_plugins.json"
    [ -f "$manifest" ] || return 0
    local install_path
    install_path=$(jq -r '(.plugins // {}) | to_entries | map(select(.key | startswith("mother@"))) | .[0].value[0].installPath // empty' "$manifest" 2>/dev/null)
    [ -n "$install_path" ] || return 0
    local cached="$install_path/hooks/mother-inject.sh"
    local own="${MOTHER_LIB_DIR:-}/../hooks/mother-inject.sh"
    [ -f "$cached" ] && [ -f "$own" ] || return 0
    if [ "$(cksum < "$cached")" != "$(cksum < "$own")" ]; then
        jq -nc --arg p "$install_path" --arg cmd "$_ATTENTION_PLUGIN_UPDATE_CMD" '
            {kind: "plugin_cache_stale", job_id: "", repo: "", branch: "",
             reason: "hook_script_differs_from_repo", since: "",
             detail: {install_path: $p}, hint: ("run: " + $cmd)}'
    fi
}

# Quota feed health. `quota_feed_stale` is raised while neither Bishop's file nor
# the statusline cache is fresh (`_quota_feed_json`, lib/state.sh): the gate then
# cannot see usage and passes. The marker file keeps `since` stable across
# refreshes; mother_attention_write (the daemon) is its only maintainer.
# Acknowledged with `mother ack quota quota_feed_stale` (acks/_quota.json),
# which applies only while the marker's `since` is unchanged.
_quota_stale_marker() { echo "$MOTHER_ROOT/quota-feed-stale.json"; }

_attention_quota_sync() {
    type _quota_feed_json >/dev/null 2>&1 || return 0
    local marker; marker=$(_quota_stale_marker)
    if [ "$(_quota_feed_json | jq -r '.stale')" = "true" ]; then
        [ -f "$marker" ] || _atomic_write "$marker" "$(jq -nc --arg s "$(_iso_now)" '{since: $s}')"
    else
        rm -f "$marker"
    fi
}

_attention_quota_items() {
    local marker; marker=$(_quota_stale_marker)
    [ -f "$marker" ] || return 0
    local since feed acked=false
    since=$(jq -r '.since // ""' "$marker" 2>/dev/null)
    if [ -f "$MOTHER_ROOT/acks/_quota.json" ] \
        && [ "$(jq -r '.quota_feed_stale.since // ""' "$MOTHER_ROOT/acks/_quota.json" 2>/dev/null)" = "$since" ]; then
        acked=true
    fi
    feed=$(_quota_feed_json)
    jq -nc --argjson f "$feed" --arg since "$since" --argjson acked "$acked" '
        {kind: "quota_feed_stale", job_id: "", repo: "", branch: "",
         reason: "quota_feed_stale", since: $since,
         detail: {acked: $acked, since: $since, feed_age_s: $f.feed_age_s},
         hint: "neither Bishop (~/.claude/budget-posture.json) nor the statusline cache is fresh, so the quota gate cannot see usage and lets work through; check `mother quota status`"}'
}

# `quota_gate_off` is raised while the safety switch is off, or off_until_reset
# before its reset (the same "open" test the gate uses, without flipping
# anything). It is derived from the switch file on every call, so it can never
# outlive the state; `since` is the switch's changed_at, so an ack
# (`mother ack quota quota_gate_off`, acks/_quota.json) lapses when the state
# changes (off -> off_until_reset rewrites changed_at). The Mac badge and this
# item together mean an open gate is never silent.
_quota_gate_off_since() {   # prints "<state>\t<since>" when the gate is open, nothing otherwise
    type _quota_gate_read >/dev/null 2>&1 || return 0
    local cur st since until
    cur=$(_quota_gate_read)
    st=$(printf '%s' "$cur" | jq -r '.state')
    case "$st" in
        off) ;;
        off_until_reset)
            until=$(_quota_int "$(printf '%s' "$cur" | jq -r '.until // 0')")
            [ "$(date +%s)" -lt "$until" ] || return 0 ;;
        *) return 0 ;;
    esac
    since=$(printf '%s' "$cur" | jq -r '.changed_at // ""')
    printf '%s\t%s\n' "$st" "$since"
}

_attention_quota_gate_items() {
    local row st since acked=false
    row=$(_quota_gate_off_since)
    [ -n "$row" ] || return 0
    st="${row%%$'\t'*}"; since="${row#*$'\t'}"
    if [ -f "$MOTHER_ROOT/acks/_quota.json" ] \
        && [ "$(jq -r '.quota_gate_off.since // ""' "$MOTHER_ROOT/acks/_quota.json" 2>/dev/null)" = "$since" ]; then
        acked=true
    fi
    jq -nc --arg st "$st" --arg since "$since" --argjson acked "$acked" '
        {kind: "quota_gate_off", job_id: "", repo: "", branch: "",
         reason: "quota_gate_off", since: $since,
         detail: {acked: $acked, since: $since, state: $st},
         hint: "the quota gate is switched off, so Mother will not pause near the limits; turn it back on with `mother quota on`"}'
}

# ---------- limiter enforcement health (L3) ----------

# `limiter_fault` is raised while the limiter mode is enforce and the limiter cannot be relied on
# (state.json stale or missing, or runner/limiter-fault.json present): dispatch has fallen back to
# fixed concurrency. Same shape as quota_feed_stale: a marker keeps `since` stable across refreshes
# (mother_attention_write, the daemon, maintains it); `mother ack limiter limiter_fault` acks it
# (acks/_limiter.json) while the marker's `since` is unchanged.
_limiter_fault_marker() { echo "$MOTHER_ROOT/limiter-fault-marker.json"; }

_attention_limiter_sync() {
    type mother_limiter_unhealthy >/dev/null 2>&1 || return 0
    local marker; marker=$(_limiter_fault_marker)
    if mother_limiter_unhealthy; then
        [ -f "$marker" ] || _atomic_write "$marker" "$(jq -nc --arg s "$(_iso_now)" '{since: $s}')"
    else
        rm -f "$marker"
    fi
}

_attention_limiter_items() {
    type mother_limiter_mode >/dev/null 2>&1 || return 0
    [ "$(mother_limiter_mode)" = "enforce" ] || return 0
    if mother_limiter_unhealthy; then
        local marker since acked=false
        marker=$(_limiter_fault_marker)
        since=$(jq -r '.since // ""' "$marker" 2>/dev/null) || since=""
        [ -n "$since" ] || since=$(_iso_now)
        if [ -f "$MOTHER_ROOT/acks/_limiter.json" ] \
            && [ "$(jq -r '.limiter_fault.since // ""' "$MOTHER_ROOT/acks/_limiter.json" 2>/dev/null)" = "$since" ]; then
            acked=true
        fi
        jq -nc --arg since "$since" --argjson acked "$acked" '
            {kind: "limiter_fault", job_id: "", repo: "", branch: "",
             reason: "limiter not running; dispatch fell back to fixed concurrency", since: $since,
             detail: {acked: $acked, since: $since},
             hint: "check `mother limiter status` and $MOTHER_ROOT/runner/limiter.err; `mother limiter mode observe` returns to observe-only; acknowledge with `mother ack limiter limiter_fault`"}'
    fi
    if [ -n "$(_quota_gate_off_since 2>/dev/null)" ]; then
        jq -nc '{kind: "limiter_enforcing_gate_off", job_id: "", repo: "", branch: "",
                 reason: "budget terms advisory (quota gate off)", since: "",
                 detail: {level: "info"},
                 hint: "the limiter enforces concurrency, backoff and ramp but not pace, reserve or interactive demand while the quota gate is off; `mother quota on` restores them"}'
    fi
}

# ---------- supervisors that outlived their job's state ----------

# `supervisor_outlived`: a live supervisor (runner/children entry) for a job that is no longer
# `running`, for more than MOTHER_SUPERVISOR_OUTLIVE_WARN_S (default 600). That is how a resume
# issued while the old supervisor was still gating sat unnoticed for 40 minutes. Local state only
# (the children entries and the job files); the derivation is the status line's own, so the text
# and this item can never disagree.
_attention_supervisor_items() {
    type mother_job_status_json >/dev/null 2>&1 || return 0
    local cf jid jf
    for cf in "${CHILDREN_DIR:-$RUNNER_DIR/children}"/*.json; do
        [ -f "$cf" ] || continue
        jid=$(jq -r '.job_id // empty' "$cf" 2>/dev/null) || continue
        [ -n "$jid" ] || continue
        jf=$(_job_path "$jid")
        [ -f "$jf" ] || continue
        [ "$(jq -r '.state // ""' "$jf" 2>/dev/null)" != "running" ] || continue
        mother_job_status_json "$jf" | jq -c --argjson warn "${MOTHER_SUPERVISOR_OUTLIVE_WARN_S:-600}" \
            --argjson now "$(date +%s)" --slurpfile job "$jf" '
            select(.outlived_s != null and .outlived_s > $warn)
            | $job[0] as $j
            | {kind: "supervisor_outlived", job_id: $j.id, repo: ($j.repo // ""), branch: ($j.branch // ""),
               reason: ("supervisor pid \(.supervisor_pid) still alive \((.outlived_s / 60) | floor) min after the job\u0027s \($j.state) state began"),
               since: (($now - .outlived_s) | todate),
               detail: {supervisor_pid: .supervisor_pid, job_state: $j.state, outlived_s: .outlived_s},
               hint: ("mother status " + $j.id)}' 2>/dev/null
    done
}

# ---------- public ----------

# mother_attention_items — print the needs-attention list as a JSON array.
mother_attention_items() {
    { _attention_runner_loop_items
      _attention_teardown_items
      _attention_residue_items
      _attention_low_disk_items
      _attention_drain_items
      _attention_job_items
      _attention_supervisor_items
      _attention_reason_items
      _attention_adherence_loop_items
      _attention_stash_items
      _attention_plugin_cache_items
      _attention_quota_items
      _attention_quota_gate_items
      _attention_limiter_items
    } | jq -cs '.' 2>/dev/null || echo '[]'
}

# mother_attention_write — atomically publish the list to
# $MOTHER_ROOT/attention.json (always valid JSON; `[]` when nothing to report).
mother_attention_write() {
    local items
    _attention_quota_sync 2>/dev/null || true
    _attention_limiter_sync 2>/dev/null || true
    items=$(mother_attention_items)
    printf '%s' "$items" | jq -e 'type == "array"' >/dev/null 2>&1 || items='[]'
    _atomic_write "$MOTHER_ROOT/attention.json" "$items"
}

# mother_attention_render_text <items_json> [--all] — human rendering used by `mother status`.
#
# Text only: --format json, attention.json and the ⚑N count are not affected by what is rendered here.
# Default view: the heading keeps the true count; items are listed newest first (by `since`) and two
# kinds that pile up by the hundreds are collapsed into one counted line each so they cannot bury the
# real items: teardown stalls waiting on Docker (docker_unreachable*) and PRs open past the stale
# threshold. `--all` renders every item, in list order.
mother_attention_render_text() {
    local items="$1" all="${2:-}" n
    n=$(printf '%s' "$items" | jq '[.[] | select(.detail.acked != true)] | length')
    echo "=== needs attention ($n) ==="
    if [ "$(printf '%s' "$items" | jq 'length')" = "0" ]; then
        echo "  (nothing needs attention)"
        return 0
    fi
    printf '%s' "$items" | jq -r --arg all "$all" --argjson days "${MOTHER_TEARDOWN_PR_OPEN_ATTENTION_DAYS:-7}" '
        def line:
            "  [" + .kind + "] " + (if .job_id != "" then .job_id else "-" end)
            + (if .reason != "" then " — " + .reason else "" end)
            + (if .detail.acked == true then " (acked)" else "" end)
            + "\n      " + .hint;
        def docker: .kind == "teardown_stalled" and ((.reason // "") | startswith("docker_unreachable"));
        def stale: .kind == "pr_open_stale";
        if $all == "--all" then .[] | line
        else
            ([.[] | select((docker | not) and (stale | not))] | sort_by((.since // "") | tostring) | reverse) as $rest
            | [.[] | select(docker)] as $d
            | [.[] | select(stale)] as $p
            | ($rest[] | line),
              (if ($d | length) > 0 then
                  "  [teardown_stalled] \($d | length) teardown\(if ($d | length) == 1 then "" else "s" end) waiting on Docker (docker_unreachable…) — mother teardowns"
               else empty end),
              (if ($p | length) > 0 then
                  "  [pr_open_stale] \($p | length) PR\(if ($p | length) == 1 then "" else "s" end) open more than \($days) days (oldest \([$p[].detail.age_days // 0] | max) d) — mother status --all"
               else empty end)
        end'
}
