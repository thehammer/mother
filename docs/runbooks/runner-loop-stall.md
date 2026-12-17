# Runbook: the runner loop has stalled

`mother-runner` is one single-threaded loop: reap, recover, resume, escalate, promote, adherence, pipeline,
dispatch, limiter, backup, archive, attention, progress, status lines, notify, sleep. If one step never
returns, nothing else happens: no job is promoted from `queued`, started, resumed or escalated, and every
marker the loop writes (`last-notify-scan.ts`, `dispatch-last.json`, `attention.json`, ...) stops at the
same moment. The process stays alive, so `mother daemon status` still says "running".

This has happened twice (the second time on 2026-12-16): the runner sat in `wait4` (bash waiting for a
child) with only the broker left as a child. The root cause is not known yet. This runbook covers how a
stall now shows itself, what is recorded and what to do.

## What a stall looks like now

- `mother status` prints `runner loop: STALLED in <phase> for <n>s (diagnostics: <file>)` above the queue
  (healthy: `runner loop: healthy (phase <p>, last tick <n>s ago)`). `mother status --format json` has a
  `runner_loop` object: `{state: healthy|stalled|not_running|unknown, phase, phase_age_s, phase_budget_s,
  last_tick_age_s, stall_secs, not_ticking, not_ticking_secs, diagnostics, runner_pid, watchdog, last_stall}`.
  Before the stall threshold is reached, a loop that has not finished an iteration for a while shows as
  `runner loop: not ticking (...)` (see "Not ticking" below). A recorded stall adds a `last stall:` line
  (`last_stall` in JSON) from the newest `runner_stalled` event in `runner/runner-events.jsonl`.
- The needs-attention list (and the statusline's `⚑N`) carries a `runner_stalled` item naming the phase and
  the bundle.
- A `queued`/`ready` job with no live supervisor reads `waiting: the runner loop is not ticking (see mother status)`
  (reason `runner_stalled`) instead of a wait that nothing is evaluating. Where:
  - `mother list` (STATUS column, `.status_line` in `--format json`) and `mother status <id>`: computed live, so the
    label appears as soon as the loop is "not ticking" and goes the moment it moves.
  - The Nostromo app and other broker clients: the broker serves status lines from `runner/status-lines.json`,
    which the loop writes. Once the watchdog has raised the stall it rewrites that file on every pass (so a job
    queued after the stall began gets the label too) and once more when the loop moves again. Between the
    start of a stall and the watchdog raising it (about `MOTHER_RUNNER_STALL_SECS` plus two check passes) the
    app still shows the last labels the loop wrote.
- `mother doctor` prints the same `runner loop:` line (exiting non-zero while the loop is stalled) and
  `stall watchdog: alive|not running`; the latter is also `.runner_loop.watchdog` in `mother status --format json`.

## How it is detected

- **Phase marker.** Before each step `_loop` writes `$RUNNER_DIR/loop-phase`
  (`<phase> <epoch> <budget_s> <poll_s> <stall_secs>`), and after each full iteration
  `$RUNNER_DIR/loop-tick.ts` (epoch). A step with its own bound declares it as `budget_s` in a sub-phase:
  `adherence_review` (`MOTHER_ADHERENCE_REVIEW_TIMEOUT` + 30), `pipeline_review`
  (`MOTHER_PIPELINE_REVIEW_TIMEOUT` + 30), `failure_route` (`MOTHER_FAILURE_ROUTE_TIMEOUT` + 30), `backup`
  (`MOTHER_BACKUP_TIMEOUT` + 30), `progress` (2 x `MOTHER_PROGRESS_TIMEOUT` + 30), `gc`
  (`MOTHER_GC_TIMEOUT` + 30). Every other step has budget 0. The marker costs no fork (bash `$SECONDS`, one
  `>` write).
- **Stalled** = the runner pid is alive and the current phase has run longer than
  `MOTHER_RUNNER_STALL_SECS` + its budget. A slow but bounded step is therefore never reported; only a step
  that outran its own bound by the threshold is.
- **Not ticking** = stalled, or the last full iteration is older than the slack AND the step in progress has
  outrun its own bound by the slack. The slack is `MOTHER_RUNNER_NOT_TICKING_SECS`, default
  max(3 x `MOTHER_POLL_INTERVAL`, 60 s), published by the runner as the marker's 6th field, so an ordinary slow
  step (a 20 s limiter tick, a slow `gh`) never trips it. `mother list`, `mother status`, `mother doctor` and the
  status-lines file all read this one predicate (`lib/runner_loop.sh`), so they cannot disagree.
- **Watchdog.** `mother-runner --stall-watchdog <runner_pid>` is started with the runner (pid file
  `$RUNNER_DIR/stall-watchdog.pid`), double-forked so it is never a child of the loop. Every
  `MOTHER_RUNNER_STALL_CHECK_SECS` it reads the marker. A stall is raised only after TWO consecutive passes
  read the same stuck step, and a pass that starts more than 3 check intervals (at least 10 s) after the
  previous pass ended is skipped: after a long host sleep the step's start time looks hours old before the
  loop has had a chance to move (`stall watchdog: skipped a pass (...)` in `runner.log`). Pass state lives in
  `$RUNNER_DIR/stall-watchdog.state`. Once per stall episode (one stuck phase instance) it:
  - appends `runner stalled: phase=<p> for <n>s, children: <pid>:<name> ...` to `runner.log`;
  - writes `$RUNNER_DIR/runner-stalled.json` `{since, phase, phase_since, stalled_s, bundle, runner_pid, children}`;
  - appends `{ts, kind: "runner_stalled", detail: {phase, stalled_s, bundle}}` to `$RUNNER_DIR/runner-events.jsonl`;
  - refreshes `attention.json` and `status-lines.json` (the loop that normally does it is the stuck one);
    `status-lines.json` again on every later pass of the episode, as its own process bounded at 60 s;
  - writes the bundle `$RUNNER_DIR/stall-<epoch>.txt` (at most 200 KB): the runner's process tree with
    command NAMES only (worker argv can carry a plan), `lsof -p` of the runner (first 40 lines: open paths,
    never contents), and a stack view (`sample <pid> 2` on macOS; `/proc/<pid>/wchan`, `status` and `stack`
    on Linux). No environment, no job documents, no logs. Only the newest 10 bundles are kept
    (`MOTHER_RUNNER_STALL_KEEP`), so they take at most about 2 MB.

  When the loop moves again it removes `runner-stalled.json`, logs `runner loop resumed (...)`, appends a
  `runner_resumed` event and rewrites `attention.json` and `status-lines.json`. A later stall is a new episode and is reported again.
  The watchdog **never signals the runner** and never restarts it. It exits when the runner pid is gone (or
  `runner.pid` names another process) and on the runner's graceful shutdown.

## What to do

1. `mother status`: confirm `runner loop: STALLED in <phase>` and note the bundle path.
2. Keep the bundle (and the `runner.log` lines around the stall); attach both to the bug report. The phase
   and the stack say which step and which wait; that is what the next fix needs.
3. Restart the runner. `mother upgrade` (drain, update, restart) or, without updating,
   `mother daemon stop && mother daemon start` (`daemon stop` escalates to SIGKILL after about 15 s, which a
   runner stuck in a wait may need). Running jobs survive the restart (their supervisors are detached);
   queued and ready jobs are picked up by the new loop.

## Knobs

| Variable | Default | Meaning |
|---|---|---|
| `MOTHER_RUNNER_STALL_WATCHDOG` | `1` | `0`: start no watchdog (the marker, status line and `mother status` still work) |
| `MOTHER_RUNNER_STALL_SECS` | `180` | seconds past a step's own bound before it counts as stalled |
| `MOTHER_RUNNER_STALL_CHECK_SECS` | `30` | watchdog check interval |
| `MOTHER_RUNNER_NOT_TICKING_SECS` | max(3 polls, 60) | slack before a waiting job's status line says the loop is not ticking |
| `MOTHER_RUNNER_STALL_KEEP` | `10` | stall bundles kept |
| `MOTHER_PIPELINE_REVIEW_TIMEOUT` | derived, `7500` | bound on one pipeline reviewer. Default: (`MOTHER_REVIEW_RATELIMIT_RETRIES` + 1) x (`MOTHER_BACKOFF_MAX_S` + `MOTHER_PIPELINE_REVIEW_RUN_S`) + 300, i.e. every `claude` attempt `mother review-phase` may make, each after the longest rate-limit wait, plus a margin (3 x (900 + 1500) + 300). A reviewer cut there is logged `reviewer <r> timed out after <n>s (treated as no findings)` and tolerated like a non-zero exit, unless NO reviewer of the cycle produced a review: then the job is held (`awaiting`/`pipeline_blocked`, `needs_attention.reason: review_incomplete`, "no reviewer produced a review"). `runner/effective-config.json` has the value in use (`pipeline_review_timeout_s`, `_source: env\|derived`) |
| `MOTHER_PIPELINE_REVIEW_RUN_S` | `1500` | one reviewer run, in the derived bound above |
| `MOTHER_FAILURE_ROUTE_TIMEOUT` | `600` | bound on one `mother route-failure`, legacy `mother reconcile --auto` and `mother escalate` from the loop |

Why 180 s: with the budgets above, the longest unbudgeted step is a notifier scan (at most 4 pushes, 5 s
each plus kill grace) or the limiter tick (`MOTHER_LIMITER_TIMEOUT`, 20 s); a dispatch pass over a large
queue is a few seconds of `jq`.
