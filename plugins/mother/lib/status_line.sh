# status_line.sh — one plain line saying what a job is doing right now.
#
# Sourced by bin/mother and bin/mother-runner (after lib/state.sh). Does not set shell options;
# inherits `set -u` from the caller.
#
#   held: <reason> since <time>        the job is waiting for something (a person, a gate, the limiter)
#   running: <what>, <duration>        work is happening, worker or gates
#   waiting: next to start             nothing holds it but the dispatch queue
#
# The line is derived from LIVE facts (is a supervisor alive, is a gate in progress, is dispatch
# drained), not just from the last-written `limiter.wait` marker: that marker is rewritten only when
# its code changes, so on its own it can say "next to start" about a job whose old supervisor is
# still gating (the 2026-11-28 incident).
#
# HARD RULE: a pure read. No `gh`, no writes. It runs on the list/status hot path and in the
# runner's status-lines tick.
#
#   mother_job_status_json <job_file> [<limiter_block_json>]
#       {phase: running|held|waiting|done, reason, text, since, supervisor_pid, gate, outlived_s}
#       reason is the closed enum: gates_running gate_fix review_wave worker limiter cost_cap
#       quota_gate gate_hold review_hold operator_hold adherence_blocked question supervisor_wait
#       dependency_wait backoff drained ratelimit_paused low_disk runner_stalled next done
#       (runner_stalled: a ready/queued job while the runner's loop is not ticking, lib/runner_loop.sh)
#       gate = {name, index, total, attempt, max_attempts, started_at} or null.
#       outlived_s = seconds a live supervisor has outlived a non-running job's state (number|null).
#   mother_job_status_line <job_file>   prints .text

: "${MOTHER_SUPERVISOR_OUTLIVE_WARN_S:=600}"

# The "runner loop is not ticking" label needs lib/runner_loop.sh; load it here so every caller gets it.
# shellcheck source=/dev/null
type mother_runner_loop_not_ticking >/dev/null 2>&1 \
    || { [ -r "${BASH_SOURCE[0]%/*}/runner_loop.sh" ] && source "${BASH_SOURCE[0]%/*}/runner_loop.sh"; }

# The derivation, as a jq program. Inputs (--argjson): now (epoch), sv (supervisor pid, 0 = worker
# lease with no pid, null = none), cur (gates current.json or null), drain (drain.json or null),
# ysince (ISO of the first quota_release_waiting_on_supervisor event after the resume, or ""),
# block (limiter block or null), warn (outlive threshold, seconds), rsince (ISO of the last transition to
# ready: the later of resumed_at and the last continuation_queued event; "" when unknown, in which case
# no `since` and no outlived_s are claimed), loopstall (true while the runner loop is not ticking).
_MOTHER_STATUS_LINE_JQ='
def iso2e: if type == "string" and length > 0 then (sub("\\.[0-9]+Z$"; "Z") | try fromdateiso8601 catch null) else null end;
def hhmm: iso2e | if . == null then null else strftime("%H:%M UTC") end;
def dur($s): ($s | floor | if . < 0 then 0 else . end) as $s
    | if $s < 60 then "<1 min"
      elif $s < 3600 then "\($s / 60 | floor) min"
      else ($s / 3600 | floor) as $h | (($s % 3600) / 60 | floor) as $m
           | if $m == 0 then "\($h) h" else "\($h) h \($m) min" end end;
def since_dur($iso): ($iso | iso2e) as $e | if $e == null then null else dur($now - $e) end;
def money: if . == null then "?" else (. * 100 | round / 100 | tostring) end;
def money2: if . == null then "?" else ((. * 100 | round / 100 | tostring) as $s
    | if ($s | test("\\.[0-9]$")) then $s + "0" elif ($s | test("\\.")) then $s else $s + ".00" end) end;
def res($phase; $reason; $body; $since):
    {phase: $phase, reason: $reason, since: $since,
     text: ((if $phase == "held" then "held: " elif $phase == "running" then "running: " elif $phase == "waiting" then "waiting: " else "" end)
            + $body
            + (if $phase == "held" and ($since | hhmm) != null then " since " + ($since | hhmm) else "" end))};
def pidtag: if $sv != null and $sv > 0 then " (supervisor pid \($sv))" else "" end;
def join_nn(a): a | map(select(. != null and . != "")) | join(", ");

. as $j
| ($j.id // "") as $id
| ($j.state // "") as $st
| ($j.activity // "") as $act
| (if ($j.gates_live | type) == "object" then
     ($cur | if type == "object" then . else null end) as $c
     | {name: ($c.name // null), index: ($c.index // null), total: ($c.total // null),
        attempt: ($j.gates_live.attempt // null), max_attempts: ($j.gates_live.max_attempts // null),
        started_at: ($c.started_at // $j.gates_live.started_at // null)}
   else null end) as $gate
| (if $gate == null then null
   else (if $gate.attempt != null then "attempt \($gate.attempt)/\($gate.max_attempts // "?")" else null end) end) as $att
| (if $gate == null then since_dur($j.started_at)
   else since_dur($gate.started_at // $j.started_at) end) as $gdur
| (if $gate != null and $gate.name != null then
     "gate \($gate.name)" + (if $gate.index != null then " (\($gate.index)/\($gate.total // "?"))" else "" end)
   else null end) as $gname
| ($j.limiter.wait // null) as $w
| ($w.since // null) as $wsince
| (if ($block | type) == "object" and ($block.concurrency | type) == "object" then
     " (allowed \($block.concurrency.allowed // "?"), effective \($block.concurrency.effective // "?")"
     + (if $block.concurrency.state == "uncalibrated" then ", uncalibrated" else "" end) + ")"
   else "" end) as $conc
| (
  if ($st == "succeeded" or $st == "failed" or $st == "cancelled") then
    res("done"; "done"; $st; null)
  elif $st == "running" then
    if $act == "gating" then
      res("running"; "gates_running"; join_nn([ (if $gname != null then $gname else "gates" end), $att, $gdur ]); null)
    elif $act == "gate_fix" then
      res("running"; "gate_fix"; join_nn([ "fixing red gates",
          (if ($j.gates.attempt // null) != null then "attempt \($j.gates.attempt)/\($j.gates.max_attempts // "?")" else null end),
          since_dur($j.gates.finished_at // $j.started_at) ]); null)
    elif $act == "review_wave" or $act == "review_rework" then
      res("running"; "review_wave"; join_nn([ (if $act == "review_rework" then "addressing review findings" else "review wave" end),
          (if ($j.review_wave.cycle // null) != null then "cycle \($j.review_wave.cycle)/\($j.review_wave.cycle_cap // "?")" else null end),
          since_dur($j.gates.finished_at // $j.started_at) ]); null)
    elif ($j.limiter_hold | type) == "object" then
      if $j.limiter_hold.at_boundary == true then
        res("held"; "limiter"; "limiter hold (\($j.limiter_hold.reason // $j.limiter_hold.code // "hold"))"; ($j.limiter_hold.boundary_since // $j.limiter_hold.since // null))
      else
        res("running"; "limiter"; "worker, limiter hold at next boundary (\($j.limiter_hold.reason // $j.limiter_hold.code // "hold"))"; null)
      end
    else
      if $sv == null then
        res("running"; "worker"; "starting"; null)
      else
        res("running"; "worker"; join_nn([ "worker (\(if $act == "" then "first attempt" else $act end))", since_dur($j.started_at) ]); null)
      end
    end
  elif $st == "awaiting" then
    ($j.paused_reason // "") as $pr
    | ($j.paused_at // null) as $since
    | (if $pr == "cost_cap" then
         res("held"; "cost_cap"; "cost cap: $\($j.actual_cost_usd // $j.live_cost_usd | money2) of $\($j.max_cost_usd | money); resume with --max-cost"; $since)
       elif ($pr | startswith("quota_")) then
         res("held"; "quota_gate"; "quota gate; resumes by itself"; $since)
       elif $pr == "limiter_hold" or $act == "limiter_hold" then
         res("held"; "limiter"; "limiter hold; resumes by itself"; $since)
       elif $pr == "gate_hold" or $act == "gate_hold" then
         res("held"; "gate_hold"; "gate hold: blocking gates still red; mother resume \($id) \"<guidance>\" or --option escalate|override_open|cancel"; $since)
       elif $pr == "review_hold" or $act == "review_hold" then
         res("held"; "review_hold"; "review hold: the review wave held the PR; mother resume \($id) \"<guidance>\" or --option override_open|cancel"; $since)
       elif $pr == "operator_hold" or $act == "operator_hold" then
         res("held"; "operator_hold"; "operator hold (\($j.operator_hold.failure_reason // "failed")): mother resume|retry|reconcile|cancel \($id)"; $since)
       elif $act == "adherence_blocked" then
         res("held"; "adherence_blocked"; "adherence blocked: review the PR, then mother resume \($id) \"<instructions>\" or mother cancel \($id)"; $since)
       else
         res("held"; "question"; "question for the operator"; $since)
       end)
    | if $sv != null and $sv > 0 then .text += "; previous run still winding down (supervisor pid \($sv))" else . end
  elif $st == "ready" or $st == "queued" then
    if $sv != null then
      if $act == "gating" then
        res("running"; "gates_running";
            "gates of the previous run" + pidtag + ", " + join_nn([ $gname, $att, $gdur ]) + "; the resumed run starts when it exits"; null)
      else
        (if $ysince != "" then $ysince elif $rsince != "" then $rsince else null end) as $since
        | res("held"; "supervisor_wait"; "waiting on " + (if $sv > 0 then "supervisor pid \($sv)" else "the previous run" end) + " to exit"; $since)
      end
    elif $loopstall then
      res("waiting"; "runner_stalled"; "the runner loop is not ticking (see mother status)"; null)
    elif $st == "queued" then
      (($j.depends_on // []) | if type == "array" then map(select(. != null and . != "")) else [] end) as $deps
      | if ($deps | length) == 0 and (($j.dep_wait.dep_id // "") | tostring) == "" then
          res("waiting"; "next"; "queued; the runner promotes it on its next tick"; null)
        else
          res("held"; "dependency_wait";
              "dependency \($j.dep_wait.dep_id // ($deps[0] | tostring)): \($j.dep_wait.message // $j.dep_wait.reason // "waiting on dependencies")"; ($j.dep_wait.checked_at // $j.dep_wait.since // null))
        end
    elif (($j.not_before // null) | type) == "number" and $j.not_before > $now then
      res("held"; "backoff"; "rate-limit backoff, starts in \(dur($j.not_before - $now))"; null)
    elif ($drain | type) == "object" then
      res("held"; "drained"; "dispatch drained (\($drain.reason // "maintenance"))"; ($drain.since // null))
    elif ($w | type) == "object" and ($w.code // "") == "ratelimit_paused" then
      res("held"; "ratelimit_paused"; "rate-limit pause: nothing new starts"; $wsince)
    elif ($w | type) == "object" and ($w.code // "") == "quota_over_cap" then
      res("held"; "quota_gate"; ($w.reason // "quota gate: over cap"); $wsince)
    elif ($w | type) == "object" and ($w.code // "") == "low_disk" then
      res("held"; "low_disk"; "low disk: dispatch paused"; $wsince)
    elif ($w | type) == "object" and ($w.code // "") == "concurrency_full" then
      res("held"; "limiter"; "limiter: \($w.reason // "concurrency full")" + $conc; $wsince)
    elif ($w | type) == "object" and ($w.source // "") == "limiter" and ($w.advisory // false) != true then
      res("held"; "limiter"; "limiter: \($w.reason // $w.code // "held")" + $conc; $wsince)
    else
      res("waiting"; "next"; "next to start"; null)
    end
  else
    res("waiting"; "next"; "next to start"; null)
  end
) as $r
| ($st == "succeeded" or $st == "failed" or $st == "cancelled") as $terminal
| (if $sv != null and $sv > 0 and $st != "running" then
     ((if $st == "ready" or $st == "queued" then (if $rsince != "" then $rsince else null end)
       elif $st == "awaiting" then $j.paused_at
       else $j.finished_at end) | iso2e) as $e
     | (if $e == null then null else ($now - $e) end)
   else null end) as $out
| ($out != null and $out > $warn) as $flagged
| $r
| (if $flagged and $terminal then
     .text += "; supervisor pid \($sv) still alive \(dur($out)) after the job finished"
   elif $flagged then
     .text += " ⚠ supervisor has outlived the job\u0027s \($st) state by \(dur($out))"
   else . end)
| . + {supervisor_pid: (if $sv != null and $sv > 0 then $sv else null end),
       gate: (if $gate != null and ($st == "running" or $st == "ready" or $st == "queued") and $act == "gating" then $gate else null end),
       outlived_s: $out, state: $st}
'

# mother_supervisor_index_load: remember, once per invocation, which jobs have a supervisor entry at all
# (one jq over runner/children/*.json). With it loaded, mother_job_status_json skips the per-job
# directory search for every job that is not in the set (most of them). Call it in the shell that then
# loops over jobs; without it each job does its own lookup, as before.
mother_supervisor_index_load() {
    local children_dir="${CHILDREN_DIR:-${RUNNER_DIR:-/nonexistent}/children}" f id
    MOTHER_SV_INDEX=" "
    MOTHER_SV_INDEX_LOADED=1
    # One jq per file: a truncated entry must not hide the entries after it.
    for f in "$children_dir"/*.json; do
        [ -f "$f" ] || continue
        id=$(jq -r '.job_id // empty' "$f" 2>/dev/null) || id=""
        [ -n "$id" ] && MOTHER_SV_INDEX="${MOTHER_SV_INDEX}${id} "
    done
}

# mother_status_json_for_done <id> <state>: for a finished job nothing is running for (needs
# mother_supervisor_index_load to have run), print the constant status object and return 0 without
# touching the job file. Returns 1 when the full derivation is needed.
mother_status_json_for_done() {
    local id="$1" state="$2"
    case "$state" in succeeded|failed|cancelled) ;; *) return 1 ;; esac
    [ "${MOTHER_SV_INDEX_LOADED:-0}" = "1" ] || return 1
    [[ "${MOTHER_SV_INDEX:- }" != *" $id "* ]] || return 1
    ! mother_job_is_leased "$id" || return 1
    printf '{"phase":"done","reason":"done","since":null,"text":"%s","supervisor_pid":null,"gate":null,"outlived_s":null,"state":"%s"}\n' "$state" "$state"
}

_MOTHER_STATUS_FALLBACK='{"phase":"waiting","reason":"next","text":"waiting: next to start","since":null,"supervisor_pid":null,"gate":null,"outlived_s":null}'

mother_job_status_json() {
    local job_file="$1" block="${2:-null}"
    local id state act sv="null" pid cur="null" drain="null" ysince="" now att resumed rsince="" ctime

    [ -r "$job_file" ] || { printf '%s\n' "$_MOTHER_STATUS_FALLBACK"; return 0; }
    printf '%s' "$block" | jq -e 'type == "object"' >/dev/null 2>&1 || block="null"
    { read -r id; read -r state; read -r act; read -r att; read -r resumed; read -r now; } < <(
        jq -r '(.id // ""), (.state // ""), (.activity // ""), (.gates_live.attempt // ""), (.resumed_at // ""), (now | floor)' "$job_file" 2>/dev/null)
    case "${now:-}" in ''|*[!0-9]*) now=$(date +%s) ;; esac

    if [ -n "${id:-}" ]; then
        if [ "${MOTHER_SV_INDEX_LOADED:-0}" = "1" ] && [[ "${MOTHER_SV_INDEX:- }" != *" $id "* ]]; then
            :   # no supervisor entry for this job at all
        elif pid=$(mother_supervisor_pid_for_job "$id" 2>/dev/null); then
            sv="$pid"
        fi
        if [ "$sv" = "null" ] && mother_job_is_leased "$id"; then
            sv=0
        fi
    fi

    # A finished job with nothing still running for it just prints its state: no derivation.
    case "$state" in
        succeeded|failed|cancelled)
            if [ "$sv" = "null" ]; then
                printf '{"phase":"done","reason":"done","since":null,"text":"%s","supervisor_pid":null,"gate":null,"outlived_s":null,"state":"%s"}\n' "$state" "$state"
                return 0
            fi ;;
    esac

    if [ -n "${att:-}" ] && [ -r "${MOTHER_ROOT:-/nonexistent}/crew/$id/gates/$att/current.json" ]; then
        cur=$(jq -c 'if type == "object" then . else null end' "$MOTHER_ROOT/crew/$id/gates/$att/current.json" 2>/dev/null) || cur="null"
        [ -n "$cur" ] || cur="null"
    fi
    if [ "$state" = "ready" ] && [ -r "${RUNNER_DIR:-/nonexistent}/drain.json" ]; then
        drain=$(jq -c 'if type == "object" then . else {} end' "$RUNNER_DIR/drain.json" 2>/dev/null) || drain='{}'
        [ -n "$drain" ] || drain='{}'
    fi
    # When the job last went ready: a resume stamps resumed_at; the supervisor's own continuation
    # write does not, so its continuation_queued event is the other source. Unknown stays "": the
    # derivation then claims no since/outlived time rather than borrowing an old timestamp.
    if [ "$sv" != "null" ] && { [ "$state" = "ready" ] || [ "$state" = "queued" ]; }; then
        rsince="$resumed"
        if [ -f "${EVENTS_DIR:-/nonexistent}/$id.jsonl" ]; then
            ctime=$(jq -rs '[ .[] | select(.kind == "continuation_queued") | .ts // empty ] | sort | .[-1] // ""' \
                "$EVENTS_DIR/$id.jsonl" 2>/dev/null) || ctime=""
            if [ -n "$ctime" ] && [[ "$ctime" > "$rsince" ]]; then rsince="$ctime"; fi
        fi
        if [ "$state" = "ready" ] && [ "$act" != "gating" ] && [ -n "$rsince" ] && [ -f "${EVENTS_DIR:-/nonexistent}/$id.jsonl" ]; then
            ysince=$(jq -rs --arg r "$rsince" '
                [ .[] | select(.kind == "quota_release_waiting_on_supervisor" and (.ts // "") >= $r) | .ts ] | sort | .[0] // ""' \
                "$EVENTS_DIR/$id.jsonl" 2>/dev/null) || ysince=""
        fi
    fi

    # A ready/queued job waits on the runner loop: when that loop is not ticking, say so instead of naming a
    # wait that nothing is evaluating (the 2026-12-16 incident: "dependency ?" on jobs with no dependencies).
    local loopstall=false
    if [ "$sv" = "null" ] && { [ "$state" = "ready" ] || [ "$state" = "queued" ]; } \
        && type mother_runner_loop_not_ticking >/dev/null 2>&1 && mother_runner_loop_not_ticking "$now"; then
        loopstall=true
    fi

    jq -c --argjson now "$now" --argjson sv "$sv" --argjson cur "$cur" --argjson drain "$drain" --argjson loopstall "$loopstall" \
        --arg ysince "$ysince" --arg rsince "$rsince" --argjson block "$block" --argjson warn "${MOTHER_SUPERVISOR_OUTLIVE_WARN_S:-600}" \
        "$_MOTHER_STATUS_LINE_JQ" "$job_file" 2>/dev/null \
        || printf '%s\n' "$_MOTHER_STATUS_FALLBACK"
}

mother_job_status_line() {
    mother_job_status_json "$@" | jq -r '.text // "waiting: next to start"'
}
