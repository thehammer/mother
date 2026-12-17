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
  last_tick_age_s, stall_secs, diagnostics, runner_pid}`.
- The needs-attention list (and the statusline's `⚑N`) carries a `runner_stalled` item naming the phase and
  the bundle.
- Every `queued`/`ready` job's status line reads `waiting: the runner loop is not ticking (see mother status)`
  (reason `runner_stalled`) instead of a wait that nothing is evaluating.
- `mother doctor` prints the same `runner loop:` line and exits non-zero while the loop is stalled.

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
- **Watchdog.** `mother-runner --stall-watchdog <runner_pid>` is started with the runner (pid file
  `$RUNNER_DIR/stall-watchdog.pid`), double-forked so it is never a child of the loop. Every
  `MOTHER_RUNNER_STALL_CHECK_SECS` it reads the marker. Once per stall episode (one stuck phase instance) it:
  - appends `runner stalled: phase=<p> for <n>s, children: <pid>:<name> ...` to `runner.log`;
  - writes `$RUNNER_DIR/runner-stalled.json` `{since, phase, phase_since, stalled_s, bundle, runner_pid, children}`;
  - appends `{ts, kind: "runner_stalled", detail: {phase, stalled_s, bundle}}` to `$RUNNER_DIR/runner-events.jsonl`;
  - refreshes `attention.json` (the loop that normally does it is the stuck one);
  - writes the bundle `$RUNNER_DIR/stall-<epoch>.txt` (at most 200 KB): the runner's process tree with
    command NAMES only (worker argv can carry a plan), `lsof -p` of the runner (first 40 lines: open paths,
    never contents), and a stack view (`sample <pid> 2` on macOS; `/proc/<pid>/wchan`, `status` and `stack`
    on Linux). No environment, no job documents, no logs.

  When the loop moves again it removes `runner-stalled.json`, logs `runner loop resumed (...)` and appends a
  `runner_resumed` event. A later stall is a new episode and is reported again.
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
| `MOTHER_PIPELINE_REVIEW_TIMEOUT` | `2400` | bound on one pipeline reviewer; a reviewer cut there is logged `reviewer <r> timed out after <n>s (treated as no findings)` and tolerated like a non-zero exit |
| `MOTHER_FAILURE_ROUTE_TIMEOUT` | `600` | bound on one `mother route-failure`, legacy `mother reconcile --auto` and `mother escalate` from the loop |

Why 180 s: with the budgets above, the longest unbudgeted step is a notifier scan (at most 4 pushes, 5 s
each plus kill grace) or the limiter tick (`MOTHER_LIMITER_TIMEOUT`, 20 s); a dispatch pass over a large
queue is a few seconds of `jq`.
