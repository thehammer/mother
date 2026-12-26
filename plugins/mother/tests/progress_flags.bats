#!/usr/bin/env bats
# progress_flags.bats — HC-11 "progress flags, statusline/switcher surfaces".
#
# Contract under test (CLAUDE.md "Progress indicator", "Typed attention reasons"):
#
#   mother-usage progress-tick raises/clears observer-owned flags in
#   $MOTHER_ROOT/progress/<id>.json `.flags[]` = [{reason, since, detail}]
#     progress_stalled  pct has not increased for longer than max(600s, stage p90 active
#                       duration [repo calibration, else fleet]) AND the worker shows no
#                       sign of life (log silent, one hung tool call, quiet backstop; a
#                       fresh commit on the branch is life); detail {stage, stuck_s[, why, idle_s]}.
#                       No log at all: the percent rule alone.
#     burn_ahead        max_cost_usd set, cost_frac >= 0.5 and cost_frac >= 2 * pct/100;
#                       detail {cost_frac, progress_frac}
#   Raise emits `attention_raised {reason}`, clear emits `attention_cleared {reason}`,
#   each once per transition. Flags never touch job JSON.
#
#   Surfaces: `mother status <id>`, `mother list` (marker ⚠stalled / ⚠burn, "(acked)"),
#   `--format json` attention_reasons always; the needs_attention list (job_attention
#   items) only when MOTHER_PROGRESS_FLAGS_ATTENTION=1.
#   Statusline: sidecar "${MOTHER_STATUSLINE_CACHE}.progress" and `≈` in mother_segment.
#   Switcher: running/awaiting rows carry the pct.
#
# Time is driven by `--now`; T0 is the fixed "now" (see progress.bats).

load 'test_helper'

T0=1792238400   # 2026-10-17T12:00:00Z

setup() {
    setup_mother_env
    export HOME="$MOTHER_ROOT/home"
    mkdir -p "$HOME"
    export MOTHER_NOTIFY_TRANSPORT=none
    unset MOTHER_PROGRESS_ENABLED MOTHER_PROGRESS_NOW MOTHER_PROGRESS_INTERVAL \
          MOTHER_PROGRESS_CALIBRATE_INTERVAL MOTHER_PROGRESS_FLAGS_ATTENTION
    JOB_REPO="Carefeed/big-repo"
    PROG_DIR="$MOTHER_ROOT/progress"
    CAL="$RUNNER_DIR/progress-calibration.json"
    SL_CACHE="$MOTHER_ROOT/sl-cache"
}

teardown() {
    teardown_mother_env
}

# ---------------------------------------------------------------------------
# Helpers (same shapes as progress.bats)
# ---------------------------------------------------------------------------

iso_at() {
    local e=$((T0 + $1))
    date -u -r "$e" +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null \
        || date -u -d "@$e" +%Y-%m-%dT%H:%M:%S.000Z
}

ev() {
    local id="$1" off="$2" kind="$3" d="${4:-}"
    [ -n "$d" ] || d='{}'
    jq -nc --arg ts "$(iso_at "$off")" --arg kind "$kind" --argjson d "$d" \
        '{ts: $ts, kind: $kind, detail: $d}' >> "$EVENTS_DIR/$id.jsonl"
}

mkjob() {
    local id="$1" state="$2" extra="${3:-.}"
    make_job "$id" "$state" \
        ".repo = \"$JOB_REPO\" | .created_at = \"2026-10-17T11:00:00.000Z\" | $extra"
}

jobset() {
    local f="$JOBS_DIR/$1.json"
    jq -c "$2" "$f" > "$f.edit" && mv "$f.edit" "$f"
}

# A running job with 600 active build seconds at T0.
build_job() {
    local id="$1" extra="${2:-.}"
    mkjob "$id" running "$extra"
    ev "$id" -700 queued '{"title":"t"}'
    ev "$id" -660 ready
    ev "$id" -600 running
    ev "$id" -600 worker_spawned '{"session_id":"s1"}'
}

tick_ok() {
    run mother-usage progress-tick --root "$MOTHER_ROOT" --now "$(iso_at "$1")"
    if [ "$status" -ne 0 ]; then
        echo "progress-tick failed (status $status): $output" >&2
        return 1
    fi
}

pj() { jq -r "$2" "$PROG_DIR/$1.json"; }

count_kind() {
    [ -f "$EVENTS_DIR/$1.jsonl" ] || { echo 0; return; }
    jq -s --arg k "$2" '[.[] | select(.kind == $k)] | length' "$EVENTS_DIR/$1.jsonl"
}

# Count of attention_raised / attention_cleared events for one reason.
count_att() {  # <id> <raised|cleared> <reason>
    [ -f "$EVENTS_DIR/$1.jsonl" ] || { echo 0; return; }
    jq -s --arg k "attention_$2" --arg r "$3" \
        '[.[] | select(.kind == $k and .detail.reason == $r)] | length' "$EVENTS_DIR/$1.jsonl"
}

flag_count() {  # <id> <reason> -> number of such flags in the progress file
    jq --arg r "$2" '[(.flags // [])[] | select(.reason == $r)] | length' "$PROG_DIR/$1.json"
}

scope_json() {
    local n="$1" bs="$2" bm="$3" p10="$4" p90="$5" sn="${6:-50}"
    jq -nc --argjson n "$n" --argjson bs "$bs" --argjson bm "$bm" \
        --argjson p10 "$p10" --argjson p90 "$p90" --argjson sn "$sn" '
        ((1 - $bs) / 0.28) as $k
        | def st(m; share): {n: $n, median_s: m, p90_s: (m * 2), share: share};
        {n: $n,
         stages: {build: st($bm; $bs), rework: st(600; 0.17 * $k), gates: st(120; 0.03 * $k),
                  review: st(300; 0.06 * $k), present: st(60; 0.02 * $k)},
         remaining_ratio: {
            start: (["build", "rework", "gates", "review", "present"]
                    | map({key: ., value: {n: $sn, p10: $p10, p50: (($p10 + $p90) / 2), p90: $p90}})
                    | from_entries),
            half: {n: 50, p10: 0.4, p50: 1.0, p90: 1.7}}}'
}

# Calibration whose build stage has median 1200s and the given p90_s.
# Usage: cal_p90 <p90_s> [fleet-only]
cal_p90() {
    local fleet repo
    fleet=$(scope_json 300 0.72 1200 0.8 3.0 | jq -c --argjson p "$1" '.stages.build.p90_s = $p')
    repo=$(scope_json 339 0.72 1200 0.5 2.0 | jq -c --argjson p "$1" '.stages.build.p90_s = $p')
    mkdir -p "$RUNNER_DIR"
    if [ "${2:-}" = fleet-only ]; then
        jq -n --argjson f "$fleet" '{fitted_at:"2026-10-16T00:00:00.000Z", min_repo_n:20, fleet:$f, repos:{}}' > "$CAL"
    else
        jq -n --argjson f "$fleet" --argjson r "$repo" \
            '{fitted_at:"2026-10-16T00:00:00.000Z", min_repo_n:20, fleet:$f, repos:{"Carefeed/big-repo":$r}}' > "$CAL"
    fi
}

# A build job whose pct reaches its 65 plateau (90% of the stage median, active
# 1080s) at the tick at offset 480 and then never moves. Ticks before: 0, 300.
#   active at offset t = 600 + t.  Plateau first visible at tick 480.
plateau_job() {
    build_job "$1" "${2:-.}"
    tick_ok 0
    tick_ok 300
    tick_ok 480
}

# Move a plateaued job on: gates start, which raises pct.
advance_job() {  # <id> <offset-of-gates_started>
    ev "$1" "$2" final_result_observed
    ev "$1" "$2" gates_started '{"attempt":1,"max_attempts":3,"head_sha":"abc1234","mode":"enforce","posture":"normal","gates":["lint"]}'
}

jobs_sum() { (cd "$JOBS_DIR" && cksum ./*.json); }

# =============================================================================
# (a) progress_stalled
# =============================================================================

@test "stalled: no flag until pct has been flat for more than the 10 minute floor, then one flag with stage and stuck_s" {
    cal_p90 300                      # p90 below the floor -> 600s threshold applies
    plateau_job s1
    [ "$(pj s1 .pct)" = "65" ]
    [ "$(flag_count s1 progress_stalled)" = "0" ]
    tick_ok 980                      # flat for ~500s
    [ "$(flag_count s1 progress_stalled)" = "0" ]
    [ "$(count_att s1 raised progress_stalled)" = "0" ]
    tick_ok 1180                     # flat for ~700s
    [ "$(flag_count s1 progress_stalled)" = "1" ]
    [ "$(pj s1 '.flags[] | select(.reason == "progress_stalled") | .detail.stage')" = "build" ]
    stuck=$(pj s1 '.flags[] | select(.reason == "progress_stalled") | .detail.stuck_s')
    awk -v s="$stuck" 'BEGIN { exit !(s > 600 && s < 900) }'
    [ -n "$(pj s1 '.flags[] | select(.reason == "progress_stalled") | .since')" ]
    [ "$(pj s1 '.flags[] | select(.reason == "progress_stalled") | .since')" != "null" ]
    [ "$(count_att s1 raised progress_stalled)" = "1" ]
}

@test "stalled: the threshold is the repo's stage p90 when that is above the floor" {
    cal_p90 1800
    plateau_job s2
    tick_ok 1180                     # ~700s flat: over the floor, under p90
    [ "$(flag_count s2 progress_stalled)" = "0" ]
    tick_ok 2180                     # ~1700s flat
    [ "$(flag_count s2 progress_stalled)" = "0" ]
    tick_ok 2400                     # ~1900s flat
    [ "$(flag_count s2 progress_stalled)" = "1" ]
}

@test "stalled: a job in a repo without calibration of its own uses the fleet stage p90" {
    cal_p90 1800 fleet-only
    plateau_job s3
    tick_ok 1180
    [ "$(flag_count s3 progress_stalled)" = "0" ]
    tick_ok 2400
    [ "$(flag_count s3 progress_stalled)" = "1" ]
}

@test "stalled: repeated ticks while stalled raise once; a later pct increase clears it once" {
    cal_p90 300
    plateau_job s4
    tick_ok 1180
    tick_ok 1200
    tick_ok 1220
    [ "$(count_att s4 raised progress_stalled)" = "1" ]
    [ "$(flag_count s4 progress_stalled)" = "1" ]
    [ "$(count_att s4 cleared progress_stalled)" = "0" ]

    advance_job s4 1300
    tick_ok 1310
    [ "$(pj s4 .pct)" -gt 65 ]
    [ "$(flag_count s4 progress_stalled)" = "0" ]
    [ "$(count_att s4 cleared progress_stalled)" = "1" ]
    tick_ok 1330
    tick_ok 1350
    [ "$(count_att s4 cleared progress_stalled)" = "1" ]
    [ "$(count_att s4 raised progress_stalled)" = "1" ]
}

# =============================================================================
# (b) paused time never stalls
# =============================================================================

@test "an awaiting job never raises progress_stalled however long it waits" {
    cal_p90 300
    plateau_job w1
    ev w1 500 awaiting_input '{"question":"q?","paused_reason":"gate_hold"}'
    jobset w1 '.state = "awaiting" | .paused_reason = "gate_hold"'
    tick_ok 520
    tick_ok 20000
    tick_ok 40000
    [ "$(flag_count w1 progress_stalled)" = "0" ]
    [ "$(count_att w1 raised progress_stalled)" = "0" ]
}

# =============================================================================
# (c) burn_ahead
# =============================================================================

# Running job with exactly 500 active build seconds (pct 30 under default calibration).
burn_job() {  # <id> <live_cost> [max_cost]
    mkjob "$1" running ".max_cost_usd = ${3:-10} | .live_cost_usd = $2"
    ev "$1" -600 queued
    ev "$1" -500 worker_spawned
}

@test "burn_ahead: 80% of the cap spent at 30% progress raises a flag with cost_frac and progress_frac" {
    burn_job b1 8
    tick_ok 0
    [ "$(pj b1 .pct)" = "30" ]
    [ "$(flag_count b1 burn_ahead)" = "1" ]
    cf=$(pj b1 '.flags[] | select(.reason == "burn_ahead") | .detail.cost_frac')
    pf=$(pj b1 '.flags[] | select(.reason == "burn_ahead") | .detail.progress_frac')
    awk -v c="$cf" 'BEGIN { exit !(c > 0.79 && c < 0.81) }'
    awk -v p="$pf" 'BEGIN { exit !(p > 0.29 && p < 0.31) }'
    [ "$(count_att b1 raised burn_ahead)" = "1" ]
    tick_ok 10
    [ "$(count_att b1 raised burn_ahead)" = "1" ]
}

@test "burn_ahead: below 50% of the cap, or spend not at least twice the progress, raises nothing" {
    burn_job b2 4                    # cost_frac 0.4 < 0.5
    burn_job b3 5.5                  # cost_frac 0.55 >= 0.5 but < 2 * 0.30
    mkjob b4 running ".live_cost_usd = 8"   # no cap at all
    ev b4 -500 worker_spawned
    tick_ok 0
    for id in b2 b3 b4; do
        [ "$(flag_count $id burn_ahead)" = "0" ]
        [ "$(count_att $id raised burn_ahead)" = "0" ]
    done
}

@test "burn_ahead: clears and reports it when progress catches up with spend" {
    burn_job b5 8
    tick_ok 0
    [ "$(flag_count b5 burn_ahead)" = "1" ]
    jobset b5 '.live_cost_usd = 3'
    tick_ok 30
    [ "$(flag_count b5 burn_ahead)" = "0" ]
    [ "$(count_att b5 cleared burn_ahead)" = "1" ]
}

# =============================================================================
# (d) surfaces and MOTHER_PROGRESS_FLAGS_ATTENTION
# =============================================================================

mk_stalled() {   # a stalled job named <id>
    cal_p90 300
    plateau_job "$1"
    tick_ok 1180
    [ "$(flag_count "$1" progress_stalled)" = "1" ]
}

_job_attention_items() {  # needs_attention job_attention items from status json
    mother status --format json | jq -c '[.needs_attention[] | select(.kind == "job_attention")]'
}

@test "flags default off: shown in status <id>, list marker and attention_reasons, but not in needs_attention" {
    mk_stalled d1
    mkjob d2 running ".max_cost_usd = 10 | .live_cost_usd = 8"   # 500 active seconds at the tick below
    ev d2 600 queued
    ev d2 681 worker_spawned
    tick_ok 1181
    run mother status d1
    [ "$status" -eq 0 ]
    [[ "$output" == *stall* ]]
    run mother status d2
    [[ "$output" == *burn* ]]

    run mother list
    [[ "$(echo "$output" | grep -E '^d1 ')" == *"⚠stalled"* ]]
    [[ "$(echo "$output" | grep -E '^d2 ')" == *"⚠burn"* ]]

    [ "$(mother list --format json | jq -r '.[] | select(.id=="d1") | .attention_reasons[0].reason')" = "progress_stalled" ]
    [ "$(mother status d2 --format json | jq -r '.job.attention_reasons[0].reason')" = "burn_ahead" ]
    [ "$(_job_attention_items)" = "[]" ]
}

@test "MOTHER_PROGRESS_FLAGS_ATTENTION=1: flags are job_attention items; ack hides them until they clear and return" {
    mk_stalled e1
    export MOTHER_PROGRESS_FLAGS_ATTENTION=1
    items=$(_job_attention_items)
    [ "$(echo "$items" | jq 'length')" = "1" ]
    [ "$(echo "$items" | jq -r '.[0].reason')" = "progress_stalled" ]
    [ "$(echo "$items" | jq -r '.[0].job_id')" = "e1" ]
    [ "$(echo "$items" | jq -r '.[0].detail.acked')" = "false" ]

    run mother ack e1 progress_stalled
    [ "$status" -eq 0 ]
    [ "$(_job_attention_items | jq -r '.[0].detail.acked')" = "true" ]
    [[ "$(mother list | grep -E '^e1 ')" == *"(acked)"* ]]
    [ "$(mother status e1 --format json | jq -r '.job.attention_reasons[0].acked')" = "true" ]

    # the condition clears and comes back: a new `since` lapses the ack
    jq '.flags[0].since = "2026-10-17T13:30:00.000Z"' "$PROG_DIR/e1.json" > "$PROG_DIR/e1.json.edit" \
        && mv "$PROG_DIR/e1.json.edit" "$PROG_DIR/e1.json"
    [ "$(_job_attention_items | jq -r '.[0].detail.acked')" = "false" ]
}

@test "ack of a progress flag works through the CLI and is audited" {
    mk_stalled e2
    run mother ack e2 progress_stalled
    [ "$status" -eq 0 ]
    [ "$(count_kind e2 attention_acked)" = "1" ]
}

@test "job-owned reasons stay in needs_attention even with MOTHER_PROGRESS_FLAGS_ATTENTION off" {
    mk_stalled f1
    jobset f1 '.attention = [{reason: "gates_incomplete", since: "2026-10-17T12:10:00.000Z"}]'
    items=$(_job_attention_items)
    [ "$(echo "$items" | jq -c '[.[].reason]')" = '["gates_incomplete"]' ]
    [ "$(mother status f1 --format json | jq -c '[.job.attention_reasons[].reason] | sort')" = '["gates_incomplete","progress_stalled"]' ]
}

# =============================================================================
# (e) observer only
# =============================================================================

@test "raising and clearing flags never changes job files and appends only attention_* / progress_* events" {
    cal_p90 300
    plateau_job o1
    tick_ok 980
    before_sum=$(jobs_sum)
    before_lines=$(wc -l < "$EVENTS_DIR/o1.jsonl")
    tick_ok 1180                     # raise
    advance_job o1 1300
    before_lines=$(wc -l < "$EVENTS_DIR/o1.jsonl")   # test-made events excluded
    tick_ok 1310                     # clear
    [ "$(jobs_sum)" = "$before_sum" ]
    [ "$(count_att o1 raised progress_stalled)" = "1" ]
    [ "$(count_att o1 cleared progress_stalled)" = "1" ]
    new_kinds=$(tail -n +$((before_lines + 1)) "$EVENTS_DIR/o1.jsonl" | jq -r .kind | sort -u)
    for k in $new_kinds; do
        case "$k" in attention_*|progress_*) ;; *) echo "unexpected event $k" >&2; return 1 ;; esac
    done
    [ "$(jq 'has("flags") or has("progress") or has("attention")' "$JOBS_DIR/o1.json")" = "false" ]
}

# =============================================================================
# (f) statusline
# =============================================================================

_seg() {
    bash -c "export MOTHER_ROOT='$MOTHER_ROOT' MOTHER_STATUSLINE_TTL=99999 MOTHER_STATUSLINE_CACHE='$SL_CACHE'
             source '$_PLUGIN_DIR/statusline/segment.sh'
             $1" 2>/dev/null
}

# Hand-written progress file: <id> <pct> <hi_s> <eta label>
mkprog() {
    mkdir -p "$PROG_DIR"
    jq -nc --argjson pct "$2" --argjson hi "$3" --arg el "$4" \
        '{v:1, pct:$pct, label:("≈\($pct)% · ETA \($el)"), stage:"build",
          eta:{lo_s:($hi - 300), hi_s:$hi, label:$el}}' > "$PROG_DIR/$1.json"
}

@test "statusline: cache keeps exactly six colon-separated fields" {
    mkjob sa running
    mkprog sa 60 1500 "~25m"
    _seg "mother_statusline_refresh '$SL_CACHE'"
    [ "$(tr -d '\n' < "$SL_CACHE" | awk -F: '{print NF}')" = "6" ]
    [ "$(wc -l < "$SL_CACHE" | tr -d ' ')" = "1" ]
}

@test "statusline: sidecar names the running job with the soonest ETA and its label" {
    mkjob sa running; mkprog sa 60 1500 "~25m"
    mkjob sb running; mkprog sb 30 3000 "~50m"
    mkjob sc awaiting; mkprog sc 80 100 "~2m"       # not running: never chosen
    mkjob sd running                                  # no progress file
    _seg "mother_statusline_refresh '$SL_CACHE'"
    [ -f "$SL_CACHE.progress" ]
    side=$(cat "$SL_CACHE.progress")
    [[ "$side" == "sa"$'\t'* ]]
    label="${side#*$'\t'}"
    [[ "$label" == *"60%"* ]]
    [[ "$label" == *"~25m"* ]]
    [[ "$label" == *"≈"* ]]
}

@test "statusline: sidecar is empty when no running job has an ETA" {
    mkjob sa awaiting; mkprog sa 60 1500 "~25m"
    mkjob sb running
    _seg "mother_statusline_refresh '$SL_CACHE'"
    [ ! -s "$SL_CACHE.progress" ]
}

@test "statusline: MOTHER_PROGRESS_ENABLED=0 writes no sidecar" {
    mkjob sa running; mkprog sa 60 1500 "~25m"
    MOTHER_PROGRESS_ENABLED=0 _seg "mother_statusline_refresh '$SL_CACHE'"
    [ ! -e "$SL_CACHE.progress" ]
    [ "$(tr -d '\n' < "$SL_CACHE" | awk -F: '{print NF}')" = "6" ]
}

@test "statusline: the segment shows the sidecar label after the running count" {
    printf '%s\n' "2:0:0:0:0:0" > "$SL_CACHE"
    printf 'sa\t%s\n' "≈60% ~25m" > "$SL_CACHE.progress"
    out=$(_seg "mother_segment")
    plain=$(printf '%s' "$out" | sed $'s/\x1b\\[[0-9;]*m//g')
    [[ "$plain" == *"▶2"* ]]
    [[ "$plain" == *"≈60% ~25m"* ]]
}

@test "statusline: the label in the segment is cut to 24 characters" {
    printf '%s\n' "1:0:0:0:0:0" > "$SL_CACHE"
    printf 'sa\t%s\n' "60%-abcdefghijklmnopqrstuvwxyz0123456789" > "$SL_CACHE.progress"
    out=$(_seg "mother_segment")
    plain=$(printf '%s' "$out" | sed $'s/\x1b\\[[0-9;]*m//g')
    [[ "$plain" == *"60%-abcdefghijklmnopqrst"* ]]        # first 24 chars
    [[ "$plain" != *"60%-abcdefghijklmnopqrstu"* ]]       # not the 25th
}

@test "statusline: no sidecar, no ≈ in the segment" {
    printf '%s\n' "1:0:0:0:0:0" > "$SL_CACHE"
    out=$(_seg "mother_segment")
    [[ "$out" != *"≈"* ]]
    [[ "$out" == *"▶1"* ]]
}

# =============================================================================
# (g) switcher rows
# =============================================================================

@test "switcher rows: running and awaiting jobs show their pct, other states stay blank" {
    command -v fzf >/dev/null || skip "mother-switcher needs fzf"
    mkjob r1 running;  mkprog r1 60 1500 "~25m"
    mkjob a1 awaiting; mkprog a1 45 1500 "~25m"
    mkjob s1 succeeded; mkprog s1 100 0 "~0m"
    mkjob q1 queued
    run mother-switcher --emit-rows
    [ "$status" -eq 0 ]
    [[ "$(echo "$output" | grep -E '^r1'$'\t')" == *"60%"* ]]
    [[ "$(echo "$output" | grep -E '^a1'$'\t')" == *"45%"* ]]
    [[ "$(echo "$output" | grep -E '^s1'$'\t')" != *"%"* ]]
    [[ "$(echo "$output" | grep -E '^q1'$'\t')" != *"%"* ]]
}

# =============================================================================
# (e) progress_stalled needs a silent worker
# =============================================================================

logline() {  # <id> <offset> <json-fields>   append one stream-json line written at T0+offset
    mkdir -p "$MOTHER_ROOT/logs"
    jq -nc --arg w "$(iso_at "$2")" --argjson f "$3" '$f + {written_at: $w}' >> "$MOTHER_ROOT/logs/$1.log"
}
# Real shape: tool_use_id changes on every heartbeat, parent_tool_use_id is the stable call id.
HB_N=0
hb() {  # <id> <offset> <elapsed> [parent-call]
    local p="${4:-toolu_t1}"; HB_N=$((HB_N + 1))
    logline "$1" "$2" "{\"type\":\"tool_progress\",\"heartbeat\":true,\"tool_use_id\":\"$p-heartbeat-$HB_N\",\"parent_tool_use_id\":\"$p\",\"tool_name\":\"Bash\",\"elapsed_time_seconds\":$3}"
}
hookhb() {  # hook heartbeat: id is hook-<Name>-<parent>-heartbeat-N
    local p="${4:-toolu_t1}"; HB_N=$((HB_N + 1))
    logline "$1" "$2" "{\"type\":\"tool_progress\",\"heartbeat\":true,\"tool_use_id\":\"hook-PostToolUse-$p-heartbeat-$HB_N\",\"parent_tool_use_id\":\"$p\",\"tool_name\":\"PostToolUse\",\"elapsed_time_seconds\":$3}"
}
mu_py() {  # run python3 with the mother-usage module as `m`; stdin is the script
    python3 - "$BATS_TEST_DIRNAME/../bin/mother-usage" "$@" <<PY
import sys, importlib.machinery, importlib.util
ld = importlib.machinery.SourceFileLoader("mu", sys.argv[1]); spec = importlib.util.spec_from_loader("mu", ld)
m = importlib.util.module_from_spec(spec); ld.exec_module(m)
$(cat)
PY
}
real() { logline "$1" "$2" '{"type":"assistant"}'; }
why() { pj "$1" '.flags[] | select(.reason == "progress_stalled") | .detail.why // "none"'; }

@test "liveness: stuck pct but a fresh non-heartbeat log line raises nothing" {
    cal_p90 300; plateau_job l1
    real l1 1100
    tick_ok 1180
    [ "$(flag_count l1 progress_stalled)" = "0" ]
}

@test "liveness: stuck pct with only heartbeats of one live tool call under the cap raises nothing" {
    cal_p90 300; plateau_job l2
    real l2 100; hb l2 1130 1000; hb l2 1160 1030
    tick_ok 1180
    [ "$(flag_count l2 progress_stalled)" = "0" ]
}

@test "liveness: the 1.5h heartbeating tool call at 150s with a fresh log is not a stall" {
    cal_p90 300; plateau_job l3
    real l3 5000; hb l3 5370 150
    tick_ok 5400
    [ "$(flag_count l3 progress_stalled)" = "0" ]
}

@test "liveness: the same tool call heartbeating past the cap is hung_tool" {
    cal_p90 300; plateau_job l4
    real l4 100; hb l4 6000 5900; hb l4 6030 5930
    tick_ok 6040
    [ "$(flag_count l4 progress_stalled)" = "1" ]
    [ "$(why l4)" = "hung_tool" ]
    [ "$(pj l4 '.flags[0].detail.idle_s')" -gt 5400 ]
}

@test "liveness: no log line past the silent bound is silent, and idle_s says how long" {
    cal_p90 300; plateau_job l5
    real l5 100
    tick_ok 1500
    [ "$(why l5)" = "silent" ]
    [ "$(pj l5 '.flags[0].detail.idle_s')" = "1400" ]
}

@test "liveness: heartbeats from different tool calls past the backstop are quiet_backstop" {
    cal_p90 300; plateau_job l6
    real l6 100; hb l6 7000 10 toolu_a; hb l6 7010 10 toolu_b
    tick_ok 7300
    [ "$(why l6)" = "quiet_backstop" ]
}

@test "liveness: a pct that has not been flat past the threshold never flags whatever the log says" {
    cal_p90 300; build_job l7
    tick_ok 0; tick_ok 300
    tick_ok 480
    [ "$(flag_count l7 progress_stalled)" = "0" ]
}

@test "liveness: a missing log falls back to the pct rule alone" {
    cal_p90 300; plateau_job l8
    tick_ok 1180
    [ "$(flag_count l8 progress_stalled)" = "1" ]
    [ "$(why l8)" = "none" ]
}

@test "liveness: an unreadable log (OSError on read) never crashes the tick and falls back to the percent rule" {
    cal_p90 300; plateau_job l9
    real l9 100
    run mu_py "$MOTHER_ROOT/logs/l9.log" <<'PYX'
import os
path = sys.argv[2]
real_open = open
def boom(p, *a, **k):
    if str(p) == path:
        raise PermissionError(13, "denied")
    return real_open(p, *a, **k)
import builtins
builtins.open = boom
print(m._log_liveness(path, 1e12))
print(m.worker_liveness(os.path.dirname(os.path.dirname(path)), {"id": "l9"}, 1e12))
PYX
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'None\nNone')" ]
    if [ "$(id -u)" != 0 ]; then
        chmod 000 "$MOTHER_ROOT/logs/l9.log"
        tick_ok 1180
        chmod 600 "$MOTHER_ROOT/logs/l9.log"
        [ "$(flag_count l9 progress_stalled)" = "1" ]
        [ "$(why l9)" = "none" ]
    fi
}

@test "liveness: a directory where the log should be falls back to the percent rule" {
    cal_p90 300; plateau_job l9d
    mkdir -p "$MOTHER_ROOT/logs/l9d.log"
    tick_ok 1180
    [ "$(flag_count l9d progress_stalled)" = "1" ]
}

@test "liveness: heartbeat ids that change every beat still make one hung tool call (real shape)" {
    cal_p90 300; plateau_job l13
    real l13 100; hb l13 5900 5800 toolu_x; hb l13 5930 5830 toolu_x; hb l13 6000 5900 toolu_x
    tick_ok 6040
    [ "$(why l13)" = "hung_tool" ]
}

@test "liveness: hook heartbeats of one parent call past the cap are hung_tool" {
    cal_p90 300; plateau_job l14
    real l14 100; hookhb l14 5900 5800 toolu_h; hookhb l14 6000 5900 toolu_h
    tick_ok 6040
    [ "$(why l14)" = "hung_tool" ]
}

@test "liveness: heartbeats of two different parent calls are not hung_tool" {
    cal_p90 300; plateau_job l15
    real l15 100; hb l15 7000 5800 toolu_a; hb l15 7010 5900 toolu_b
    tick_ok 7300
    [ "$(flag_count l15 progress_stalled)" = "1" ]
    [ "$(why l15)" = "quiet_backstop" ]
}

@test "liveness: heartbeat id fallback strips -heartbeat-N and hook-Name- when parent_tool_use_id is absent; neither means no call" {
    run mu_py <<'PYX'
f = m._heartbeat_call_id
print(f({"tool_use_id": "toolu_A-heartbeat-3"}))
print(f({"tool_use_id": "hook-PostToolUse-toolu_A-heartbeat-12"}))
print(f({"parent_tool_use_id": "toolu_P", "tool_use_id": "x-heartbeat-1"}))
print(f({}), f({"tool_use_id": ""}), f({"tool_use_id": 5}))
PYX
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'toolu_A\ntoolu_A\ntoolu_P\nNone None None')" ]
}

@test "liveness: malformed JSON lines and partial first and last lines are skipped" {
    cal_p90 300; plateau_job l16
    printf '%s\n' '{"type":"assistant","written_at":"2026-10-17T1' 'not json at all' > "$MOTHER_ROOT/logs/l16.log" 2>/dev/null \
        || { mkdir -p "$MOTHER_ROOT/logs"; printf '%s\n' '{"type":"assistant","written_at":"2026-10-17T1' 'not json at all' > "$MOTHER_ROOT/logs/l16.log"; }
    real l16 1150
    printf '{"type":"assistant","written_at":"2026-10-1' >> "$MOTHER_ROOT/logs/l16.log"   # torn last line
    tick_ok 1180
    [ "$(flag_count l16 progress_stalled)" = "0" ]
}

@test "liveness: a heartbeat line with no tool_use_id never crashes and is not one call" {
    cal_p90 300; plateau_job l17
    real l17 100
    logline l17 7000 '{"type":"tool_progress","heartbeat":true,"elapsed_time_seconds":5800}'
    logline l17 7010 '{"type":"tool_progress","heartbeat":true,"elapsed_time_seconds":5900}'
    tick_ok 7300
    [ "$(flag_count l17 progress_stalled)" = "1" ]
    [ "$(why l17)" = "quiet_backstop" ]
}

@test "liveness: a written_at in the future (clock skew) is not silence and raises nothing" {
    cal_p90 300; plateau_job l18
    real l18 100; real l18 5000
    tick_ok 1180
    [ "$(flag_count l18 progress_stalled)" = "0" ]
}

@test "liveness: one log line larger than the tail leaves no complete line; liveness uses mtime, so no backstop (accepted)" {
    cal_p90 300; plateau_job l19
    head -c 400000 /dev/zero | tr '\0' 'x' > "$MOTHER_ROOT/logs/l19.log"; echo >> "$MOTHER_ROOT/logs/l19.log"
    # mtime is the real clock, far after T0 + 1180 only in the future: silent_s clamps to 0
    tick_ok 1180
    [ "$(flag_count l19 progress_stalled)" = "0" ]
}

# --- the commit-life check: local git only, refs resolved one by one --------------------

mkrepo() {  # <dir> <branch>  -> a repo whose default branch has no commits on <branch> yet
    git init -q "$1" && git -C "$1" checkout -q -b "$2"
    git -C "$1" config user.email t@t; git -C "$1" config user.name t
}
commit_at() {  # <dir> <epoch>
    GIT_AUTHOR_DATE="$2 +0000" GIT_COMMITTER_DATE="$2 +0000" git -C "$1" commit -q --allow-empty -m c
}
commit_age() {  # <dir> <branch> <now>
    mu_py "$1" "$2" "$3" <<'PYX'
print(m._branch_commit_age_s({"work_dir": sys.argv[2], "branch": sys.argv[3]}, float(sys.argv[4])))
PYX
}

@test "commit life: a local-only branch with a fresh commit has an age (no origin ref)" {
    mkrepo "$BATS_TEST_TMPDIR/r1" feat; commit_at "$BATS_TEST_TMPDIR/r1" $((T0 - 120))
    run commit_age "$BATS_TEST_TMPDIR/r1" feat "$T0"
    [ "$status" -eq 0 ]; [ "$output" = "120.0" ]
}

@test "commit life: an origin-only ref (no local branch) has an age" {
    mkrepo "$BATS_TEST_TMPDIR/r2" main; commit_at "$BATS_TEST_TMPDIR/r2" $((T0 - 300))
    git -C "$BATS_TEST_TMPDIR/r2" update-ref refs/remotes/origin/feat HEAD
    run commit_age "$BATS_TEST_TMPDIR/r2" feat "$T0"
    [ "$status" -eq 0 ]; [ "$output" = "300.0" ]
}

@test "commit life: both refs present takes the newest" {
    mkrepo "$BATS_TEST_TMPDIR/r3" feat; commit_at "$BATS_TEST_TMPDIR/r3" $((T0 - 5000))
    git -C "$BATS_TEST_TMPDIR/r3" update-ref refs/remotes/origin/feat HEAD
    commit_at "$BATS_TEST_TMPDIR/r3" $((T0 - 60))
    run commit_age "$BATS_TEST_TMPDIR/r3" feat "$T0"
    [ "$output" = "60.0" ]
}

@test "commit life: neither ref resolves is None and never raises" {
    mkrepo "$BATS_TEST_TMPDIR/r4" main; commit_at "$BATS_TEST_TMPDIR/r4" $((T0 - 60))
    run commit_age "$BATS_TEST_TMPDIR/r4" feat "$T0"
    [ "$status" -eq 0 ]; [ "$output" = "None" ]
    run commit_age "$BATS_TEST_TMPDIR/nonexistent" feat "$T0"
    [ "$output" = "None" ]
}

@test "commit life: a fresh local-only commit suppresses a stall that a stale one does not" {
    cal_p90 300
    plateau_job c1 ".work_dir = \"$BATS_TEST_TMPDIR/c1\" | .branch = \"feat\""
    mkrepo "$BATS_TEST_TMPDIR/c1" feat
    commit_at "$BATS_TEST_TMPDIR/c1" $((T0 + 1180 - 600))     # 10 min old: life
    real c1 100
    tick_ok 1180
    [ "$(flag_count c1 progress_stalled)" = "0" ]

    plateau_job c2 ".work_dir = \"$BATS_TEST_TMPDIR/c2\" | .branch = \"feat\""
    mkrepo "$BATS_TEST_TMPDIR/c2" feat
    commit_at "$BATS_TEST_TMPDIR/c2" $((T0 + 1500 - 4000))    # over the 30 min life window
    real c2 100
    tick_ok 1500
    [ "$(flag_count c2 progress_stalled)" = "1" ]
    [ "$(why c2)" = "silent" ]
}

@test "lazy liveness: a callable is not invoked until the percent is stuck past the threshold" {
    run mu_py <<'PYX'
calls = []
def live():
    calls.append(1)
    return {"silent_s": 9999.0, "quiet_s": 0.0, "hb_tool_s": None, "hb_single": False}
obj = lambda stuck: {"signals": {"elapsed_active_s": stuck, "cost": None}, "stage": "build",
                     "pct": 40, "paused": False}
prev = {"pct": 40, "signals": {"pct_moved_at_active_s": 0}}
fl, _ = m._progress_flags(obj(100), prev, None, 0.0, live)
print(len(fl), len(calls))
fl, _ = m._progress_flags(obj(100000), prev, None, 0.0, live)
print(len(fl), len(calls), fl[0]["detail"]["why"])
PYX
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf '0 0\n1 1 silent')" ]
}

@test "liveness: only the log tail is read" {
    cal_p90 300; plateau_job l10
    head -c 3000000 /dev/zero | tr '\0' 'x' > "$MOTHER_ROOT/logs/l10.log"; echo >> "$MOTHER_ROOT/logs/l10.log"
    real l10 1150
    run python3 - "$BATS_TEST_DIRNAME/../bin/mother-usage" "$MOTHER_ROOT/logs/l10.log" <<'PY'
import sys, importlib.machinery, importlib.util
ld = importlib.machinery.SourceFileLoader("mu", sys.argv[1]); spec = importlib.util.spec_from_loader("mu", ld)
m = importlib.util.module_from_spec(spec); ld.exec_module(m)
lines, _ = m._log_tail_lines(sys.argv[2])
print(sum(len(l) for l in lines) <= m.PROGRESS_LOG_TAIL_BYTES, len(lines))
PY
    [ "$status" -eq 0 ]
    [ "$output" = "True 1" ]
    tick_ok 1180
    [ "$(flag_count l10 progress_stalled)" = "0" ]
}

@test "liveness: the flag clears when activity resumes" {
    cal_p90 300; plateau_job l11
    real l11 100
    tick_ok 1500
    [ "$(flag_count l11 progress_stalled)" = "1" ]
    real l11 1550
    tick_ok 1560
    [ "$(flag_count l11 progress_stalled)" = "0" ]
    [ "$(count_att l11 cleared progress_stalled)" = "1" ]
}

@test "liveness: mother status renders the idle reason" {
    cal_p90 300; plateau_job l12
    real l12 100
    tick_ok 1500
    run mother status l12
    [[ "$output" == *"no worker activity for 23m in build"* ]]
}
