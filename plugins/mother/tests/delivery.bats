#!/usr/bin/env bats
# delivery.bats — behaviour of `mother delivery`, a read-only delivery report.
#
# Every id, label, branch, repo, cost and time here is invented.
# Assertions go through `--format json` except where the table text itself is the
# requirement. Avoid `[[ ]]` for assertions: macOS bash 3.2 does not fail a test on it.

load 'test_helper'
load 'gh_mock'

setup() {
    setup_mother_env
    export METRICS_DIR="$MOTHER_ROOT/metrics"
    mkdir -p "$METRICS_DIR"
    gh_mock_install
}

teardown() {
    teardown_mother_env
}

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

REPO_URL="https://github.com/demo/widgets"

_u() { printf '%s/pull/%s' "$REPO_URL" "$1"; }

# _t <day-of-January-2026> <HH:MM[:SS]>
_t() {
    local time="$2"
    case "$time" in ??:??) time="$time:00" ;; esac
    printf '2026-01-%sT%sZ' "$1" "$time"
}

# ISO-8601 UTC, <seconds> before now.
_ago() {
    local e=$(( $(date +%s) - $1 ))
    date -u -r "$e" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$e" +%Y-%m-%dT%H:%M:%SZ
}

# _job <id> <pr-number|-> <created_at> <finished_at|null> [extra-jq]
# A succeeded demo/widgets job costing $1.00 (complete). Jobs sharing a PR number
# share its head branch feat/demo-pr<N>.
_job() {
    local id="$1" pr="$2" created="$3" finished="$4" extra="${5:-.}"
    local url="" branch="feat/demo-$id"
    if [ "$pr" != "-" ]; then url=$(_u "$pr"); branch="feat/demo-pr$pr"; fi
    make_job "$id" succeeded \
        '.repo = "widgets" | .repo_path = "/nonexistent/demo-widgets"
         | .branch = "'"$branch"'" | .created_at = "'"$created"'"
         | .finished_at = (if "'"$finished"'" == "null" then null else "'"$finished"'" end)
         | .pr_url = (if "'"$url"'" == "" then null else "'"$url"'" end)
         | .actual_cost_usd = 1.0 | .actual_cost_complete = true
         | '"$extra"
}

# _ev <job> <ts> <kind> [detail-json]
_ev() {
    jq -nc --arg ts "$2" --arg k "$3" --argjson d "${4:-{\}}" \
        '{ts: $ts, kind: $k, detail: $d}' >> "$EVENTS_DIR/$1.jsonl"
}

# _archive <id> — move a live job (and its events) to archive/YYYY-MM/.
_archive() {
    local id="$1" month dir
    month=$(jq -r '(.finished_at // .created_at)[0:7]' "$JOBS_DIR/$id.json")
    dir="$ARCHIVE_DIR/$month"
    mkdir -p "$dir"
    mv "$JOBS_DIR/$id.json" "$dir/$id.json"
    if [ -f "$EVENTS_DIR/$id.jsonl" ]; then
        mv "$EVENTS_DIR/$id.jsonl" "$dir/$id.events.jsonl"
    fi
}

# _pr <number> <OPEN|MERGED|CLOSED> <createdAt> [mergedAt-or-closedAt]
_pr() {
    local url merged=null closed=null
    url=$(_u "$1")
    case "$2" in
        MERGED) merged="$4"; closed="$4" ;;
        CLOSED) closed="$4" ;;
    esac
    gh_mock_set_pr "$url" "$2" "feat/demo-pr$1"
    gh_mock_set_pr_times "$url" "$3" "$merged" "$closed"
    gh_mock_set_pr_files "$url" src/app.py
}

# _run_ci <pr-number> <run-id> <sha> <conclusion> <created_at> [run_attempt]
_run_ci() {
    local n="$1"; shift
    gh_mock_add_run demo/widgets "feat/demo-pr$n" "$@"
}

# _open_pr <number> <isDraft> <head-sha>
_open_pr() {
    _pr "$1" OPEN "2025-12-01T00:00:00Z"
    gh_mock_set_open_pr "$(_u "$1")" "$2" "feat/demo-pr$1" "$3"
}

_metrics() { printf '%s\n' "$1" >> "$METRICS_DIR/runs.jsonl"; }

# ---------------------------------------------------------------------------
# Runners and assertions
# ---------------------------------------------------------------------------

# _report [args...] — run `mother delivery --format json`, stdout into $J.
# Default range: all of January 2026.
_report() {
    local args=("$@")
    if [ "$#" -eq 0 ]; then args=(--from 2026-01-01 --to 2026-01-31); fi
    if ! J=$(mother delivery "${args[@]}" --format json 2>"$BATS_TEST_TMPDIR/err"); then
        echo "mother delivery ${args[*]} failed:" >&2
        cat "$BATS_TEST_TMPDIR/err" >&2
        return 1
    fi
}

_jan() { _report --from 2026-01-01 --to 2026-01-31 "$@"; }

# _is <jq boolean expression> — assert it against $J.
_is() {
    if ! printf '%s' "$J" | jq -e "def near(\$x): . != null and ((. - \$x) | fabs) < 0.01; $1" >/dev/null; then
        echo "assertion failed: $1" >&2
        printf '%s\n' "$J" | jq . >&2 || printf '%s\n' "$J" >&2
        return 1
    fi
}

_ids() { printf '%s' "$J" | jq -r '[.jobs_detail[].id] | sort | join(" ")'; }

# _out_has <fixed-string> — assert $output contains it.
_out_has() {
    printf '%s\n' "$output" | grep -qiF -- "$1" \
        || { echo "output lacks '$1':" >&2; printf '%s\n' "$output" >&2; return 1; }
}

_calls() { grep -c -- "$1" "$MOTHER_ROOT/mock-gh-calls" || true; }

# ===========================================================================
# Range
# ===========================================================================

@test "delivery: includes jobs from the start of --from through the whole --to day, and nothing outside" {
    _job before  - "$(_t 09 20:00)" "$(_t 09 23:59:59)"
    _job at-from - "$(_t 09 20:00)" "$(_t 10 00:00:00)"
    _job late-to - "$(_t 20 20:00)" "$(_t 20 23:59:59)"
    _job after   - "$(_t 20 20:00)" "$(_t 21 00:00:00)"
    _job unfinished - "$(_t 15 10:00)" null '.state = "running"'

    _report --from 2026-01-10 --to 2026-01-20 --no-github
    _is '.jobs.total == 2'
    [ "$(_ids)" = "at-from late-to" ]
    _is '.from | startswith("2026-01-10T00:00:00")'
    _is '.to | startswith("2026-01-21T00:00:00")'
}

@test "delivery: --from and --to on the same date covers that one day" {
    _job one - "$(_t 10 08:00)" "$(_t 10 12:00)"
    _report --from 2026-01-10 --to 2026-01-10 --no-github
    _is '.jobs.total == 1'
}

@test "delivery: Nh, Nd and Nw count back from now, and --to defaults to now" {
    _job fresh - "$(_ago 7500)"   "$(_ago 7200)"
    _job older - "$(_ago 260000)" "$(_ago 259200)"

    _report --from 3h --no-github
    [ "$(_ids)" = "fresh" ]
    _report --from 1h --no-github
    _is '.jobs.total == 0'
    _report --from 2d --no-github
    [ "$(_ids)" = "fresh" ]
    _report --from 1w --no-github
    [ "$(_ids)" = "fresh older" ]
    _report --from 1w --to 1d --no-github
    [ "$(_ids)" = "older" ]
}

@test "delivery: counts jobs by outcome" {
    _job s1 - "$(_t 10 10:00)" "$(_t 10 11:00)"
    _job f1 - "$(_t 10 10:00)" "$(_t 10 11:00)" '.state = "failed"'
    _job c1 - "$(_t 10 10:00)" "$(_t 10 11:00)" '.state = "cancelled"'
    _jan --no-github
    _is '.jobs | .total == 3 and .succeeded == 1 and .failed == 1 and .cancelled == 1 and .other == 0'
}

# ===========================================================================
# Filters
# ===========================================================================

_filter_fleet() {
    _job a - "$(_t 10 10:00)" "$(_t 10 11:00)" \
        '.branch = "feat/demo-a" | .actual_branch = "" | .origin = {label: "nightly", project: "gizmo"}'
    _job b - "$(_t 10 10:00)" "$(_t 10 11:00)" \
        '.branch = "chore/demo-b" | .actual_branch = "feat/demo-b-real" | .origin = {label: "nightly-2", project: "gizmo-x"}'
    _job c - "$(_t 10 10:00)" "$(_t 10 11:00)" \
        '.branch = "feat/demo-c" | .actual_branch = "chore/demo-c-real" | .repo = "gadgets"
         | .origin = {label: "adhoc", project: "gizmo"}'
    _job d - "$(_t 10 10:00)" "$(_t 10 11:00)" '.branch = "fix/demo-d" | .repo = "gadgets"'
}

@test "delivery: --branch-prefix matches the actual branch, falling back to the assigned branch" {
    _filter_fleet
    _jan --no-github --branch-prefix feat/
    [ "$(_ids)" = "a b" ]
}

@test "delivery: --label, --project and --repo each match exactly" {
    _filter_fleet
    _jan --no-github --label nightly
    [ "$(_ids)" = "a" ]
    _jan --no-github --project gizmo
    [ "$(_ids)" = "a c" ]
    _jan --no-github --repo gadgets
    [ "$(_ids)" = "c d" ]
}

@test "delivery: filters combine with AND" {
    _filter_fleet
    _jan --no-github --project gizmo --repo gadgets
    [ "$(_ids)" = "c" ]
    _jan --no-github --branch-prefix feat/ --label nightly-2
    [ "$(_ids)" = "b" ]
}

# ===========================================================================
# Live and archived records
# ===========================================================================

_mixed_fleet() {
    _job m1 1 "$(_t 10 10:00)" "$(_t 10 11:00)" '.actual_cost_usd = 2.0'
    _job m2 1 "$(_t 11 10:00)" "$(_t 11 10:30)" '.actual_cost_usd = 3.0'
    _job m3 2 "$(_t 12 10:00)" "$(_t 12 10:20)" '.actual_cost_usd = 4.0'
    _job m4 - "$(_t 13 10:00)" "$(_t 13 10:10)" '.state = "failed"'
    local j
    for j in m1 m2 m3; do
        _ev "$j" "$(_t 10 10:01)" worker_spawned
        _ev "$j" "$(_t 10 10:05)" final_result_observed
    done
    _ev m2 "$(_t 10 10:06)" gate_fix_started
    _pr 1 MERGED "$(_t 10 10:50)" "$(_t 11 12:00)"
    _pr 2 MERGED "$(_t 12 10:15)" "$(_t 12 13:00)"
    _run_ci 1 11 sha-m1 success "$(_t 10 10:55)"
    _run_ci 2 21 sha-m3 failure "$(_t 12 10:16)"
}

_normalized() { printf '%s' "$J" | jq -S 'del(.from, .to) | .jobs_detail |= sort_by(.id)'; }

@test "delivery: archived jobs and their events give the same figures as live ones" {
    _mixed_fleet
    _jan
    _is '.jobs.total == 4 and .prs.total == 2 and .prs.merged == 2'
    local live archived
    live=$(_normalized)

    _archive m1
    _archive m3
    _archive m4
    _jan
    archived=$(_normalized)
    [ "$live" = "$archived" ] || { diff <(echo "$live") <(echo "$archived") >&2; return 1; }
}

@test "delivery: a job recorded both live and archived is counted once" {
    _job twice 1 "$(_t 10 10:00)" "$(_t 10 11:00)" '.actual_cost_usd = 2.5'
    _pr 1 MERGED "$(_t 10 10:50)" "$(_t 11 12:00)"
    mkdir -p "$ARCHIVE_DIR/2026-01"
    cp "$JOBS_DIR/twice.json" "$ARCHIVE_DIR/2026-01/twice.json"

    _jan
    _is '.jobs.total == 1 and (.jobs_detail | length) == 1'
    _is '.cost.per_job.total_usd | near(2.5)'
    _is '.rework.follow_up_jobs == 0'
}

@test "delivery: unreadable job records are counted and reported, and the rest still appear" {
    _job ok - "$(_t 10 10:00)" "$(_t 10 11:00)"
    echo '{"id": "broken-live", ' > "$JOBS_DIR/broken-live.json"
    mkdir -p "$ARCHIVE_DIR/2026-01"
    echo 'not json' > "$ARCHIVE_DIR/2026-01/broken-arch.json"

    _jan --no-github
    _is '.unreadable_records == 2 and .jobs.total == 1'

    run mother delivery --from 2026-01-01 --to 2026-01-31 --no-github
    [ "$status" -eq 0 ]
    _out_has "2 job records could not be read"
}

# ===========================================================================
# First-pass PR checks
# ===========================================================================

# One merged PR #1: opened 10:00 on the 10th, merged 10:00 on the 12th.
_one_pr() {
    _job p1 1 "$(_t 10 09:00)" "$(_t 10 10:30)"
    _pr 1 MERGED "$(_t 10 10:00)" "$(_t 12 10:00)"
}

# _verdict <passed|failed|cancelled|unknown>
_verdict() {
    _jan
    _is ".first_pass | .total == 1 and .$1 == 1 and (.passed + .failed + .cancelled + .unknown) == 1"
}

@test "first-pass: success, skipped and neutral runs with at least one success pass" {
    _one_pr
    _run_ci 1 11 sha-a success "$(_t 10 10:05)"
    _run_ci 1 12 sha-a skipped "$(_t 10 10:05)"
    _run_ci 1 13 sha-a neutral "$(_t 10 10:05)"
    _verdict passed
    _is '.first_pass.rate | near(1)'
    _is '.first_pass.known == 1'
}

@test "first-pass: any failure on the first head commit fails it" {
    _one_pr
    _run_ci 1 11 sha-a success "$(_t 10 10:05)"
    _run_ci 1 12 sha-a failure "$(_t 10 10:06)"
    _verdict failed
    _is '.first_pass.rate | near(0)'
}

@test "first-pass: timed_out and startup_failure count as failed" {
    _job p1 1 "$(_t 10 09:00)" "$(_t 10 10:30)"
    _job p2 2 "$(_t 10 09:00)" "$(_t 10 10:30)"
    _pr 1 MERGED "$(_t 10 10:00)" "$(_t 12 10:00)"
    _pr 2 MERGED "$(_t 10 10:00)" "$(_t 12 10:00)"
    _run_ci 1 11 sha-a timed_out "$(_t 10 10:05)"
    _run_ci 2 21 sha-b startup_failure "$(_t 10 10:05)"
    _jan
    _is '.first_pass | .failed == 2 and .total == 2'
}

@test "first-pass: a cancelled run with no failure is cancelled, not passed" {
    _one_pr
    _run_ci 1 11 sha-a success "$(_t 10 10:05)"
    _run_ci 1 12 sha-a cancelled "$(_t 10 10:05)"
    _verdict cancelled
    _is '.first_pass.rate == null and .first_pass.known == 1'
}

@test "first-pass: a failure outranks a cancellation" {
    _one_pr
    _run_ci 1 11 sha-a cancelled "$(_t 10 10:05)"
    _run_ci 1 12 sha-a failure "$(_t 10 10:05)"
    _verdict failed
}

@test "first-pass: only skipped runs, or a run still in progress, is unknown" {
    _job p1 1 "$(_t 10 09:00)" "$(_t 10 10:30)"
    _job p2 2 "$(_t 10 09:00)" "$(_t 10 10:30)"
    _pr 1 MERGED "$(_t 10 10:00)" "$(_t 12 10:00)"
    _pr 2 OPEN "$(_t 10 10:00)"
    _run_ci 1 11 sha-a skipped "$(_t 10 10:05)"
    _run_ci 2 21 sha-b success "$(_t 10 10:05)"
    _run_ci 2 22 sha-b pending "$(_t 10 10:05)"
    _jan
    _is '.first_pass | .unknown == 2 and .passed == 0 and .rate == null and .known == 0 and .total == 2'
}

@test "first-pass: a rerun that turned green does not erase the failed first attempt" {
    _one_pr
    _run_ci 1 11 sha-a success "$(_t 10 10:05)" 2
    gh_mock_set_run_attempt1 demo/widgets 11 sha-a failure "$(_t 10 10:05)"
    _verdict failed
}

@test "first-pass: when the first attempt of a rerun cannot be read the verdict is unknown" {
    _one_pr
    _run_ci 1 11 sha-a success "$(_t 10 10:05)" 2
    _verdict unknown
}

@test "first-pass: a red first head commit fails the PR even when a later commit is green" {
    _one_pr
    _run_ci 1 11 sha-first failure "$(_t 10 10:05)"
    _run_ci 1 12 sha-second success "$(_t 10 11:00)"
    _verdict failed
}

@test "first-pass: a PR with no runs is unknown" {
    _one_pr
    _verdict unknown
}

@test "first-pass: runs created before the PR opened or after it merged are ignored" {
    _one_pr
    _run_ci 1 10 sha-old failure "$(_t 10 09:59)"
    _run_ci 1 11 sha-a success "$(_t 10 10:05)"
    _run_ci 1 12 sha-a failure "$(_t 12 10:30)"
    _verdict passed
}

@test "first-pass: runs after a PR was closed unmerged are ignored" {
    _job p1 1 "$(_t 10 09:00)" "$(_t 10 10:30)"
    _pr 1 CLOSED "$(_t 10 10:00)" "$(_t 11 10:00)"
    _run_ci 1 11 sha-late success "$(_t 11 11:00)"
    _verdict unknown
}

@test "first-pass: the earliest run is found even beyond the first page of results" {
    _one_pr
    local dir="$MOTHER_ROOT/gh/actions/demo_widgets"
    mkdir -p "$dir"
    jq -nc '[range(0; 100) | {id: (1000 + .), head_sha: "sha-later", run_attempt: 1, status: "completed",
                              conclusion: "success", created_at: "2026-01-11T10:00:00Z"}]
            + [{id: 1, head_sha: "sha-first", run_attempt: 1, status: "completed",
                conclusion: "failure", created_at: "2026-01-10T10:01:00Z"}]' \
        > "$dir/feat_demo_pr1.json"
    _verdict failed
}

@test "first-pass: rate is passed over passed plus failed, one verdict per PR" {
    local n
    for n in 1 2 3 4; do
        _job "p$n" "$n" "$(_t 10 09:00)" "$(_t 10 10:30)"
        _pr "$n" MERGED "$(_t 10 10:00)" "$(_t 12 10:00)"
    done
    _job p1-again 1 "$(_t 10 11:00)" "$(_t 10 11:30)"
    _run_ci 1 11 sha-1 success "$(_t 10 10:05)"
    _run_ci 2 21 sha-2 failure "$(_t 10 10:05)"
    _run_ci 3 31 sha-3 cancelled "$(_t 10 10:05)"
    _jan
    _is '.prs.total == 4'
    _is '.first_pass | .passed == 1 and .failed == 1 and .cancelled == 1 and .unknown == 1'
    _is '.first_pass | .known == 3 and .total == 4 and (.rate | near(0.5))'
}

# ===========================================================================
# Rework
# ===========================================================================

@test "rework: later jobs on the same PR are follow-ups, with their cost" {
    _job first  1 "$(_t 10 10:00)" "$(_t 10 11:00)" '.actual_cost_usd = 5.0'
    _job second 1 "$(_t 11 10:00)" "$(_t 11 11:00)" '.actual_cost_usd = 2.0'
    _job third  1 "$(_t 12 10:00)" "$(_t 12 11:00)" '.actual_cost_usd = 0.5'
    _job solo   2 "$(_t 10 10:00)" "$(_t 10 11:00)"
    _jan --no-github
    _is '.prs.total == 2'
    _is '.rework | .prs_with_follow_up == 1 and .prs_total == 2 and .follow_up_jobs == 2 and .max_on_one_pr == 2'
    _is '.rework.follow_up_cost | (.usd | near(2.5)) and .known == 2 and .total == 2 and .minimum == false'
}

@test "rework: a follow-up outside the range or the filters still counts against the PR" {
    _job first  1 "$(_t 10 10:00)" "$(_t 10 11:00)" '.origin = {label: "nightly"}'
    _job second 1 "$(_t 25 10:00)" "$(_t 25 11:00)" '.origin = {label: "adhoc"}'
    _report --from 2026-01-10 --to 2026-01-11 --label nightly --no-github
    _is '.jobs.total == 1'
    _is '.rework | .prs_with_follow_up == 1 and .follow_up_jobs == 1'
}

@test "rework: a job with no PR url belongs to the PR on the same repo and head branch" {
    _job first 1 "$(_t 10 10:00)" "$(_t 10 11:00)"
    _job by-branch - "$(_t 11 10:00)" "$(_t 11 11:00)" '.branch = "feat/demo-pr1"'
    _job other-repo - "$(_t 11 10:00)" "$(_t 11 11:00)" '.branch = "feat/demo-pr1" | .repo = "gadgets"'
    _jan --no-github
    _is '.prs.total == 1'
    _is '.rework | .prs_with_follow_up == 1 and .follow_up_jobs == 1'
}

@test "rework: branch linking uses the actual branch when the job has one" {
    _job first 1 "$(_t 10 10:00)" "$(_t 10 11:00)"
    _job by-actual - "$(_t 11 10:00)" "$(_t 11 11:00)" '.branch = "feat/demo-other" | .actual_branch = "feat/demo-pr1"'
    _jan --no-github
    _is '.rework.follow_up_jobs == 1'
}

@test "rework: jobs that reworked internally are counted; missing or broken events are unknown, not clean" {
    local j
    for j in adh gate rev clean none broken; do
        _job "$j" - "$(_t 10 10:00)" "$(_t 10 11:00)"
    done
    _ev adh "$(_t 10 10:10)" adherence_rework_kicked
    _ev gate "$(_t 10 10:10)" gate_fix_started
    _ev rev "$(_t 10 10:10)" review_rework_started
    _ev clean "$(_t 10 10:10)" worker_spawned
    _ev broken "$(_t 10 10:10)" worker_spawned
    echo '{"ts": "2026-01-10T10:1' >> "$EVENTS_DIR/broken.jsonl"
    _jan --no-github
    _is '.rework.inside_jobs | .count == 3 and .known == 4 and .total == 6'
}

# ===========================================================================
# Open to merge, and the Swift split
# ===========================================================================

# _merged <n> <hours-open> — job plus a PR merged that many hours after 00:00 on the 10th.
_merged() {
    _job "o$1" "$1" "$(_t 09 22:00)" "$(_t 09 23:00)"
    _pr "$1" MERGED "$(_t 10 00:00)" "$(_t 10 "$(printf '%02d' "$2"):00")"
}

@test "open-to-merge: median time from open to merge, over merged PRs only" {
    _merged 1 1
    _merged 2 2
    _merged 3 6
    _job open 4 "$(_t 10 10:00)" "$(_t 10 11:00)"
    _pr 4 OPEN "$(_t 10 10:00)"
    _jan
    _is '.prs | .total == 4 and .merged == 3 and .state_unknown == 0'
    _is '.open_to_merge.all | .median_s == 7200 and .known == 3 and .total == 3'
}

@test "open-to-merge: split by whether a changed path ends in .swift" {
    _merged 1 1
    _merged 2 3
    gh_mock_set_pr_files "$(_u 1)" Sources/Demo/View.swift README.md
    gh_mock_set_pr_files "$(_u 2)" docs/notes.md .swiftlint.yml
    _jan
    _is '.open_to_merge.swift | .median_s == 3600 and .known == 1'
    _is '.open_to_merge.no_swift | .median_s == 10800 and .known == 1'
    _is '.open_to_merge.split_unknown.known == 0'
}

@test "open-to-merge: a truncated file list with no Swift in it is unknown, with Swift in it is swift" {
    _merged 1 2
    _merged 2 4
    local paths=() i
    for i in $(seq 1 100); do paths+=("src/file$i.py"); done
    gh_mock_set_pr_files "$(_u 1)" "${paths[@]}"
    gh_mock_set_pr_changed_files "$(_u 1)" 140
    paths[7]="Sources/Demo/Thing.swift"
    gh_mock_set_pr_files "$(_u 2)" "${paths[@]}"
    gh_mock_set_pr_changed_files "$(_u 2)" 140
    _jan
    _is '.open_to_merge.split_unknown | .known == 1 and .median_s == 7200'
    _is '.open_to_merge.swift | .known == 1 and .median_s == 14400'
    _is '.open_to_merge.no_swift | .known == 0 and .median_s == null'
}

@test "open-to-merge: a PR gh cannot describe is state-unknown and widens the total, not the median" {
    _merged 1 2
    _job lost 2 "$(_t 10 10:00)" "$(_t 10 11:00)"
    _jan
    _is '.prs | .total == 2 and .merged == 1 and .state_unknown == 1'
    _is '.open_to_merge.all | .median_s == 7200 and .known == 1 and .total == 2'
}

# ===========================================================================
# Duration and its split
# ===========================================================================

_split_is() {  # _split_is <id> <wb> <worker> <rework> <gates> <reviews> <other> <wa>
    _is '.jobs_detail[] | select(.id == "'"$1"'") | .split
         | .waiting_before == '"$2"' and .worker == '"$3"' and .rework == '"$4"' and .gates == '"$5"'
           and .reviews == '"$6"' and .other == '"$7"' and .waiting_after == '"$8"
}

@test "duration: the seven parts add up, running to the last event when it follows finished_at" {
    _job full - "$(_t 10 10:00)" "$(_t 10 10:53)"
    _ev full "$(_t 10 10:00)" queued
    _ev full "$(_t 10 10:05)" worker_spawned
    _ev full "$(_t 10 10:25)" final_result_observed
    _ev full "$(_t 10 10:25)" gates_started '{"attempt":1,"gates":["unit"]}'
    _ev full "$(_t 10 10:30)" gates_completed
    _ev full "$(_t 10 10:30)" gate_fix_started
    _ev full "$(_t 10 10:30)" worker_spawned
    _ev full "$(_t 10 10:40)" final_result_observed
    _ev full "$(_t 10 10:40)" gates_started '{"attempt":2,"gates":["unit"]}'
    _ev full "$(_t 10 10:42)" gates_completed
    _ev full "$(_t 10 10:42)" review_cycle_started
    _ev full "$(_t 10 10:52)" review_cycle_completed
    _ev full "$(_t 10 10:52)" pr_marked_ready
    _ev full "$(_t 10 10:53)" succeeded
    _ev full "$(_t 10 11:00)" adherence_review_spawned
    _ev full "$(_t 10 11:05)" adherence_reviewed

    _jan --no-github
    _is '.jobs_detail[0].duration_s == 3900'
    _split_is full 300 1200 600 420 900 60 420
    _is '.duration | .median_s == 3900 and .total_s == 3900 and .known == 1 and .total == 1'
    _is '.duration.split | .known == 1 and .total == 1 and .seconds.worker == 1200 and .seconds.waiting_after == 420'
    _is '.duration.split.shares | (.worker | near(1200 / 3900)) and (([.[]] | add) | near(1))'
}

@test "duration: a pause for the operator counts as waiting, not work" {
    _job paused - "$(_t 10 10:00)" "$(_t 10 11:20)"
    _ev paused "$(_t 10 10:00)" worker_spawned
    _ev paused "$(_t 10 10:10)" awaiting_input '{"question":"demo?"}'
    _ev paused "$(_t 10 11:10)" resumed
    _ev paused "$(_t 10 11:10)" worker_spawned
    _ev paused "$(_t 10 11:20)" final_result_observed
    _ev paused "$(_t 10 11:20)" succeeded
    _jan --no-github
    _is '.jobs_detail[0].duration_s == 4800'
    _split_is paused 0 1200 0 0 0 0 3600
}

@test "duration: no events, a broken event line, or no worker start leaves the split unknown but the duration known" {
    _job noev    - "$(_t 10 10:00)" "$(_t 10 10:10)"
    _job broken  - "$(_t 10 10:00)" "$(_t 10 10:20)"
    _job nospawn - "$(_t 10 10:00)" "$(_t 10 10:50)" '.state = "cancelled"'
    _job good    - "$(_t 10 10:00)" "$(_t 10 10:40)"
    _ev broken "$(_t 10 10:01)" worker_spawned
    echo 'garbage{' >> "$EVENTS_DIR/broken.jsonl"
    _ev nospawn "$(_t 10 10:01)" queued
    _ev good "$(_t 10 10:00)" worker_spawned
    _ev good "$(_t 10 10:40)" final_result_observed

    _jan --no-github
    _is '[.jobs_detail[] | select(.split == null) | .id] | sort == ["broken", "noev", "nospawn"]'
    _is '.duration | .known == 4 and .total == 4 and .total_s == 7200 and .median_s == 1800'
    _is '.duration.split | .known == 1 and .total == 4 and .seconds.worker == 2400'
}

@test "duration: with no usable events every split figure is unknown, not zero" {
    _job noev - "$(_t 10 10:00)" "$(_t 10 10:10)"
    _jan --no-github
    _is '.duration.split | .known == 0 and .total == 1'
    _is '.duration.split.shares | has("worker") and ([.[]] | all(. == null))'
}

# ===========================================================================
# Waiting to merge: the merged figure
# ===========================================================================

@test "merge wait: from the end of the last job before the merge to the merge" {
    _job w1 1 "$(_t 10 09:00)" "$(_t 10 10:00)"
    _job w2 1 "$(_t 10 11:00)" "$(_t 10 12:00)"
    _job w3-after 1 "$(_t 10 16:00)" "$(_t 10 17:00)"
    _pr 1 MERGED "$(_t 10 10:00)" "$(_t 10 15:00)"
    _jan
    _is '.merge_wait | .median_s == 10800 and .known == 1 and .total == 1'
}

# ===========================================================================
# Waiting now
# ===========================================================================

# _waiting <id> <pr> <finished-seconds-ago> [extra-jq]
_waiting() {
    _job "$1" "$2" "$(_ago $(( $3 + 600 )))" "$(_ago "$3")" "${4:-.}"
}

@test "waiting now: open PRs whose work is done, with wait times and head-commit checks" {
    _waiting r1 1 3600
    _waiting r2 2 10800
    _waiting r3 3 36000
    _waiting r4 4 10800
    _open_pr 1 false head-1
    _open_pr 2 false head-2
    _open_pr 3 false head-3
    _open_pr 4 false head-4
    gh_mock_set_check_runs head-1 unit:success lint:success
    gh_mock_set_check_runs head-2 unit:failure
    gh_mock_set_check_runs head-3 unit:pending

    _report --from 1w
    _is '.waiting_now | .count == 4 and .repos_known == 1 and .repos_total == 1 and .known == 4 and .total == 4'
    _is '.waiting_now.median_wait_s >= 10800 and .waiting_now.median_wait_s < 10950'
    _is '.waiting_now.max_wait_s >= 36000 and .waiting_now.max_wait_s < 36150'
    _is '.waiting_now.checks | .green == 1 and .red == 1 and .pending == 1 and .unknown == 1'
    _is '[.waiting_now.prs[] | {(.url): .checks}] | add
         | ."'"$(_u 1)"'" == "green" and ."'"$(_u 2)"'" == "red"'
    [ "$(_calls '^pr list')" -eq 1 ]
    [ "$(_calls 'check-runs')" -eq 4 ]
}

@test "waiting now: excludes drafts, PRs with unfinished work, and PRs whose latest job did not succeed" {
    _waiting draft 1 3600
    _open_pr 1 true head-1

    _waiting done-2 2 7200
    _job running-2 - "$(_ago 600)" null '.state = "running" | .branch = "feat/demo-pr2"'
    _open_pr 2 false head-2

    _waiting ok-3 3 7200
    _waiting failed-later-3 3 3600 '.state = "failed"'
    _open_pr 3 false head-3

    _waiting failed-first-4 4 7200 '.state = "failed"'
    _waiting ok-later-4 4 3600
    _open_pr 4 false head-4

    _open_pr 9 false head-9

    _report --from 1w
    _is '[.waiting_now.prs[].url] == ["'"$(_u 4)"'"]'
    _is '.waiting_now.count == 1'
}

@test "waiting now: ignores the date range, including when no job matches it" {
    _job ancient 1 "2025-06-01T09:00:00Z" "2025-06-01T10:00:00Z"
    _open_pr 1 false head-1
    _jan
    _is '.jobs.total == 0 and .waiting_now.count == 1'

    run mother delivery --from 2026-01-01 --to 2026-01-31
    [ "$status" -eq 0 ]
    _out_has "no jobs matched"
    _out_has "Waiting"
}

@test "waiting now: honours the filters" {
    _waiting a 1 3600 '.origin = {label: "nightly"}'
    _waiting b 2 3600 '.origin = {label: "adhoc"}'
    _open_pr 1 false head-1
    _open_pr 2 false head-2
    _report --from 1w --label nightly
    _is '[.waiting_now.prs[].url] == ["'"$(_u 1)"'"]'
}

@test "waiting now: asks each repo for its open PRs once" {
    _waiting a 1 3600
    _waiting b 2 3600
    _waiting c - 3600 '.repo = "gadgets" | .branch = "feat/demo-g" | .pr_url = "https://github.com/demo/gadgets/pull/1"'
    _open_pr 1 false head-1
    _open_pr 2 false head-2
    _report --from 1w
    _is '.waiting_now | .repos_total == 2 and .repos_known == 2 and .count == 2'
    [ "$(_calls '^pr list')" -eq 2 ]
}

# ===========================================================================
# Cost
# ===========================================================================

@test "cost: median and total per job when every cost is complete" {
    _job a - "$(_t 10 10:00)" "$(_t 10 11:00)" '.actual_cost_usd = 2.0'
    _job b - "$(_t 10 10:00)" "$(_t 10 11:00)" '.actual_cost_usd = 4.0'
    _jan --no-github
    _is '.cost.per_job | (.median_usd | near(3)) and (.total_usd | near(6)) and .minimum == false and .known == 2 and .total == 2'
}

@test "cost: a missing cost is unknown, never zero, and makes the totals a minimum" {
    _job a - "$(_t 10 10:00)" "$(_t 10 11:00)" '.actual_cost_usd = 2.0'
    _job b - "$(_t 10 10:00)" "$(_t 10 11:00)" '.actual_cost_usd = 4.0'
    _job c - "$(_t 10 10:00)" "$(_t 10 11:00)" 'del(.actual_cost_usd, .actual_cost_complete)'
    _jan --no-github
    _is '.cost.per_job | (.median_usd | near(3)) and (.total_usd | near(6)) and .minimum == true and .known == 2 and .total == 3'
    _is '.jobs_detail[] | select(.id == "c") | .cost_usd == null'

    run mother delivery --from 2026-01-01 --to 2026-01-31 --no-github
    [ "$status" -eq 0 ]
    _out_has 'at least $6'
    _out_has '2 of 3 known'
}

@test "cost: an incomplete cost makes the totals a minimum" {
    _job a - "$(_t 10 10:00)" "$(_t 10 11:00)" '.actual_cost_usd = 2.0'
    _job b - "$(_t 10 10:00)" "$(_t 10 11:00)" '.actual_cost_usd = 5.0 | .actual_cost_complete = false'
    _jan --no-github
    _is '.cost.per_job | (.total_usd | near(7)) and .minimum == true and .known == 2'
    _is '.jobs_detail[] | select(.id == "b") | .cost_complete == false'

    run mother delivery --from 2026-01-01 --to 2026-01-31 --no-github
    _out_has 'at least $7'
}

@test "cost: without the job flag, completeness comes from the job's usage rows, else it is unknown" {
    local j
    for j in rows-ok rows-partial no-rows; do
        _job "$j" - "$(_t 10 10:00)" "$(_t 10 11:00)" 'del(.actual_cost_complete)'
    done
    _metrics '{"schema":2,"job_id":"rows-ok","stage":"cody","cost_usd":1.0,"cost_complete":true}'
    _metrics '{"schema":2,"job_id":"rows-partial","stage":"cody","cost_usd":0.5,"cost_complete":true}'
    _metrics '{"schema":2,"job_id":"rows-partial","stage":"adherence","cost_usd":0.5,"cost_complete":false}'
    _jan --no-github
    _is '[.jobs_detail[] | {(.id): .cost_complete}] | add
         | ."rows-ok" == true and ."rows-partial" == false and has("no-rows") and ."no-rows" == null'
    _is '.cost.per_job.minimum == true'
}

@test "cost: per merged PR sums every job on the PR, while all-in uses only report spend" {
    _job in  1 "$(_t 10 10:00)" "$(_t 10 11:00)" '.actual_cost_usd = 2.0'
    _job out 1 "$(_t 25 10:00)" "$(_t 25 11:00)" '.actual_cost_usd = 5.0'
    _pr 1 MERGED "$(_t 10 10:50)" "$(_t 26 10:00)"
    _report --from 2026-01-10 --to 2026-01-11
    _is '.cost.per_merged_pr | (.median_usd | near(7)) and .known == 1 and .total == 1 and .minimum == false'
    _is '.cost.all_in | (.usd_per_merged_pr | near(2)) and .merged_prs == 1 and .minimum == false'
}

@test "cost: one job of unknown cost makes that PR's cost unknown, and all-in a minimum" {
    _job a 1 "$(_t 10 10:00)" "$(_t 10 11:00)" '.actual_cost_usd = 2.0'
    _job b 1 "$(_t 11 10:00)" "$(_t 11 11:00)" 'del(.actual_cost_usd, .actual_cost_complete)'
    _job c 2 "$(_t 10 10:00)" "$(_t 10 11:00)" '.actual_cost_usd = 3.0'
    _pr 1 MERGED "$(_t 10 10:50)" "$(_t 12 10:00)"
    _pr 2 MERGED "$(_t 10 10:50)" "$(_t 12 10:00)"
    _jan
    _is '.cost.per_merged_pr | (.median_usd | near(3)) and .known == 1 and .total == 2'
    _is '.cost.all_in | (.usd_per_merged_pr | near(2.5)) and .minimum == true'
    _is '.rework.follow_up_cost | .known == 0 and .total == 1 and .usd == null'
}

@test "cost: all-in is unknown when any PR's state is unknown" {
    _job a 1 "$(_t 10 10:00)" "$(_t 10 11:00)"
    _job b 2 "$(_t 10 10:00)" "$(_t 10 11:00)"
    _pr 1 MERGED "$(_t 10 10:50)" "$(_t 12 10:00)"
    _jan
    _is '.cost.all_in | has("usd_per_merged_pr") and .usd_per_merged_pr == null'
}

# ===========================================================================
# GitHub unavailable
# ===========================================================================

_gh_fleet() {
    local n
    for n in 1 2 3 4 5 6 7 8 9 10 11 12; do
        _job "g$n" "$n" "$(_t 10 10:00)" "$(_t 10 11:00)"
        _pr "$n" MERGED "$(_t 10 10:50)" "$(_t 12 10:00)"
    done
}

_github_figures_unknown() {
    _is '.jobs.total == 12 and .prs.total == 12 and .prs.merged == null and .prs.state_unknown == 12'
    _is '.first_pass | .unknown == 12 and .passed == 0 and .rate == null and .total == 12'
    _is '.open_to_merge.all | .median_s == null and .known == 0 and .total == 12'
    _is '.merge_wait | .median_s == null and .known == 0'
    _is '.waiting_now | has("count") and .count == null and .repos_known == 0 and .repos_total == 1'
    _is '.cost.per_merged_pr.median_usd == null and .cost.all_in.usd_per_merged_pr == null'
    _is '.cost.per_job.total_usd | near(12)'
}

@test "--no-github: makes no gh call and reports every GitHub figure as unknown" {
    _gh_fleet
    _jan --no-github
    _is '.github == false'
    _github_figures_unknown
    [ ! -s "$MOTHER_ROOT/mock-gh-calls" ]
}

@test "--no-github: the table still prints and says unknown" {
    _gh_fleet
    run mother delivery --from 2026-01-01 --to 2026-01-31 --no-github
    [ "$status" -eq 0 ]
    _out_has "unknown"
    [ ! -s "$MOTHER_ROOT/mock-gh-calls" ]
}

@test "failing gh: the report still prints, exit 0, and gives up after 5 consecutive failures" {
    _gh_fleet
    export GH_MOCK_FAIL_ALL=1
    _jan
    _is '.github == true'
    _github_figures_unknown
    [ "$(wc -l < "$MOTHER_ROOT/mock-gh-calls" | tr -d ' ')" -eq 5 ]
}

@test "missing gh: the report still prints, exit 0, with GitHub figures unknown" {
    _gh_fleet
    # A PATH holding every tool except gh, so no real gh can be reached.
    local nogh="$MOTHER_ROOT/nogh-bin" d oldpath="$PATH"
    mkdir -p "$nogh"
    local IFS=:
    for d in $PATH; do
        [ "$d" = "$_MOCK_BIN" ] && continue
        ln -s "$d"/* "$nogh"/ 2>/dev/null || true
    done
    unset IFS
    rm -f "$nogh/gh"
    PATH="$nogh"
    run command -v gh
    [ "$status" -ne 0 ]
    _jan
    PATH="$oldpath"
    _github_figures_unknown
}

# ===========================================================================
# Read-only, empty, arguments, table, entry point
# ===========================================================================

_tree_snapshot() {
    ( cd "$MOTHER_ROOT" && find . ! -name mock-gh-calls -print | sort \
        && find . -type f ! -name mock-gh-calls -exec cksum {} + | sort -k3 )
}

@test "delivery: changes no file under MOTHER_ROOT" {
    _mixed_fleet
    _archive m1
    _open_pr 5 false head-5
    _waiting idle 5 3600
    _metrics '{"schema":2,"job_id":"m1","stage":"cody","cost_usd":2.0,"cost_complete":true}'
    gh_mock_set_check_runs head-5 unit:success
    local before after
    before=$(_tree_snapshot)

    run mother delivery --from 2026-01-01
    [ "$status" -eq 0 ]
    run mother delivery --from 2026-01-01 --format json
    [ "$status" -eq 0 ]

    after=$(_tree_snapshot)
    [ "$before" = "$after" ] || { diff <(echo "$before") <(echo "$after") >&2; return 1; }
}

@test "delivery: with no matching jobs says so and exits 0" {
    run mother delivery --from 2026-01-01 --to 2026-01-31
    [ "$status" -eq 0 ]
    _out_has "no jobs matched"
}

@test "delivery: bad arguments exit 2" {
    run mother delivery --from 2026-01-01
    [ "$status" -eq 0 ]

    local args
    for args in "" \
                "--from" \
                "--from yesterday" \
                "--from 2026-13-40" \
                "--from 7d --to soon" \
                "--from 2026-01-20 --to 2026-01-10" \
                "--from 7d --format yaml" \
                "--from 7d --bogus" \
                "--from 7d stray"; do
        # shellcheck disable=SC2086
        run mother delivery $args
        [ "$status" -eq 2 ] || { echo "args '$args': status $status: $output" >&2; return 1; }
    done
}

@test "delivery: table has the header, summary line, every section, and coverage counts" {
    _job t1 1 "$(_t 10 10:00)" "$(_t 10 11:10)"
    _job t2 2 "$(_t 10 10:00)" null '.state = "running"'
    _job t3 2 "$(_t 10 10:00)" "$(_t 10 11:10)" '.state = "failed"'
    _pr 1 MERGED "$(_t 10 11:00)" "$(_t 11 11:00)"
    _pr 2 OPEN "$(_t 10 11:00)"

    run mother delivery --from 2026-01-01 --to 2026-01-31
    [ "$status" -eq 0 ]
    _out_has "Delivery report"
    _out_has "2026-01-01 00:00 UTC to "
    printf '%s\n' "$output" | grep -Eq '2 jobs \(.*\), 2 PRs \(1 merged\)'
    local s
    for s in "First-pass PR checks" "Rework" "Open to merge" "Job duration" "Waiting to merge" "Cost"; do
        _out_has "$s"
    done
    _out_has "1h 10m"
    _out_has "2 of 2 known"
}

@test "mother-usage delivery --root gives the same report" {
    _mixed_fleet
    _jan
    local via_mother
    via_mother=$(_normalized)
    J=$(mother-usage delivery --root "$MOTHER_ROOT" --from 2026-01-01 --to 2026-01-31 --format json)
    [ "$(_normalized)" = "$via_mother" ]
}

@test "duration: bookkeeping events written after the work ended do not extend it" {
    _job done - "$(_t 10 10:00)" "$(_t 10 11:00)"
    _ev done "$(_t 10 10:00)" worker_spawned
    _ev done "$(_t 10 11:00)" final_result_observed
    _ev done "$(_t 13 10:00)" teardown_completed
    _jan --no-github
    _is '.jobs_detail[0].duration_s == 3600'
}

@test "cost: a missing cost does not mark the per-job median \"at least\"" {
    _job a - "$(_t 10 10:00)" "$(_t 10 11:00)" '.actual_cost_usd = 2.0'
    _job b - "$(_t 10 10:00)" "$(_t 10 11:00)" 'del(.actual_cost_usd, .actual_cost_complete)'
    run mother delivery --from 2026-01-01 --to 2026-01-31 --no-github
    _out_has 'median $2.00, total at least $2.00'
}

@test "open-to-merge: the table says how many PRs had an unknown state" {
    _job a 1 "$(_t 10 10:00)" "$(_t 10 11:00)"
    run mother delivery --from 2026-01-01 --to 2026-01-31 --no-github
    _out_has 'PR state unknown for 1'
}
