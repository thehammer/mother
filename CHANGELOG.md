# Changelog

All notable changes to Mother are documented here. Format based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versioning is
[SemVer](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

- **`mother delivery`: a read-only report on how jobs turn into merged PRs.** `mother delivery --from <when> [--to <when>]` with `--branch-prefix`, `--label`, `--project`, `--repo`, `--no-github` and `--format json` reports first-pass PR checks, follow-up jobs and rework, time from PR open to merge (split by Swift), job duration and where it went, PRs waiting to merge now, and cost per job and per merged PR. Live and archived jobs count alike. It writes nothing; anything it cannot read is `unknown`, and every figure says how many items it covers. `mother retro` output is unchanged. Tests: `tests/delivery.bats`.
- **Dependents wait for the work to reach their own base, and can be moved to a replacement job.** `--depends-on` was met by any merged PR, whatever branch it merged into, so dependents could start from a base without their parent's work. A dependency is now met only when the work reaches the dependent's base: merged into it directly, contained in it, or carried there by a later PR from the intermediate branch (`wait:` / `blocked:merged_to_other_branch` otherwise; `mother status` names both branches). A dependency in another repo must reach that repo's default branch. **On upgrade:** queued jobs whose dependency merged into another branch will show as waiting or blocked, including ones a cached `merged` answer would have released; `mother force-start <id> --ignore-deps` releases one. `mother retry`, `mother escalate` and failure routing now put a job with dependencies back to `queued` instead of `ready`, so they go through the same gate. New `mother replace-dep <old> <new> [--dry-run]` and `mother add --replaces <old>` move the dependents of a cancelled or replaced job (events `dependency_replaced`, `job_replaced`). Tests: `tests/dependencies.bats`, `tests/replace_dep.bats`.
- **Every blocking review finding needs an answer before a job reports ready, and observe mode can now hold on review findings.** In `lenses.mode: observe` the wave used to ship whatever it found: a job ended `succeeded` with blocking findings nobody was told about, and a skipped or crashed lens looked like a clean review. Now blocking findings get **one answer turn** in the worker's session (`mother finding answer <id> --fixed [--commit SHA]` or `--dismissed --reason TEXT`; `mother finding list`; `review_rework_started` with `purpose: "answer"`). `fixed` counts only for a commit newer than the reviewed head that is on HEAD and, for a PR job, on origin; a `target: human` or `phi-security` finding cannot be dismissed, a worker answers only its own job's findings, and a success with dismissals shows their count (`succeeded.dismissed`, `[DISMISSED:N]`, `mother status`). **Findings still unanswered hold the job `awaiting` / `review_hold`**, and the first line of the question reads `Do not merge yet: N blocking review findings have no answer (f1, ...).`, so it reaches the origin's notice. **Off switch: `MOTHER_LENSES_OBSERVE_FIX=0`** (environment or `config.env`) turns off the turn, the hold and the PR-body block; the outcome is still recorded and shown. The PR body may be public, so it carries the summary only of a fixed finding (lens, severity and id otherwise), no dismissal reasons and no `@` mentions. A run resumed with guidance from a review hold, or released from a limiter park during the answer turn, may succeed without a new commit when its review concludes `clean` or `answered` on a pushed head. No turn starts under conservative posture (the hold still applies) or after an API-error result. Lenses are not run again after the turn, and observe still never changes a PR's draft state (it does now write the review block in the body; `override_open` on an observe hold no longer runs `gh pr ready`). Every concluded wave records `review_wave.outcome` (`unanswered`, `not_run`, `incomplete`, `not_applicable`, `answered`, `clean`) with `findings`, `answers`, `not_run` and `answer_turn`; reviews that did not run (posture, budget, error, merge error) never hold but say so in the `succeeded` event (`review`, `reviews_not_run`), `mother list` (`[REVIEWS-NOT-RUN]`, `[REVIEWS-INCOMPLETE]`, `[REVIEW-UNANSWERED]`), `mother status`, the PR body and the `UserPromptSubmit` hook (which now also announces review holds). New event `review_answers_recorded`; `review_wave_completed` gains `outcome`. Enforce mode's loop, cycle cap, hold and draft handling are unchanged; it records and shows answers too, and writes the review block on a hold. Tests: `tests/review_answers.bats`.
- **Quality gates run once: workers test their change, Mother runs the gates.** In a repo with `.mother/crew.yml` the gates ran at least twice per job (the worker prompt told workers to run `mother gates run` and the repo's pre-PR check, then Mother ran the gates on the same commit). The prompt now says: run only the tests for what you changed, plus the formatter or linter on those files; do not run the gates, the full suite or the pre-PR check; say which tests you ran. The pre-PR RWX check now applies only to repos without `.mother/crew.yml`, and `gates-enforce.md`, the gate-escalation summary and `agents/archie.md` agree. **Observe mode now has a fix turn**, which replaces the worker's own run as its feedback: a red blocking gate resumes the worker's session with the gate name, output excerpt and hint, then the gates run again, up to `max_attempts`. It never touches the PR and never holds: still red at the limit, the job succeeds with `gates.status: failed`. There is no fix turn under conservative posture, for pipeline jobs, or with `MOTHER_GATES_OBSERVE_FIX=0` (the off switch; default on). `mother gates run` still works by hand. Tests: `tests/gates_enforce.bats`, `tests/gates_lifecycle.bats`, `tests/gates_runner.bats`.
- **Quota caps in `config.env` are honoured.** `lib/state.sh` and the statusline segment applied their 90% defaults before `config.env` was read, and the loader skips a variable that is already set, so `MOTHER_QUOTA_CAP_5H_PCT`, `MOTHER_QUOTA_CAP_7D_PCT` and `MOTHER_QUOTA_FEED_MAX_AGE_S` in `config.env` were silently ignored by the runner and `mother quota`. Precedence is now environment, then `config.env`, then the default. Tests: `tests/quota_gate.bats`.
- **`deliverable: local` plans finish `succeeded` instead of failing `no_pr_no_push` and being re-run.** Plans whose product lives outside the repo (music and art packs, research reports, data under an application-support folder) leave the repo untouched by design, so they ended `failed` / `no_pr_no_push`, reconciled nothing and went to `operator_hold`, or (2026-12-29, job `20261228T222336Z-8c7733ae`) were escalated to tier 2 and re-run from scratch after the first run had finished all the work; six times in three days. A plan can now say `deliverable: local` next to `no_pr` in its YAML block; `mother add` stores `deliverable: "local"`, accepts only `pr` / `local`, and rejects it together with `no_pr: true` or a pipeline plan. `mother-run-job` then requires a final result reporting success and an untouched repo (clean `git status`, no commits ahead of `base_sha`, read before the main-dir restore), and ends `succeeded` with no PR, emitting `local_deliverable {summary, ...}` (the summary also rides on the `succeeded` event). A dirty tree or commits ahead fail `local_deliverable_touched_repo`; no success result `local_deliverable_no_result`; an unreadable repo `local_deliverable_check_indeterminate`. Failure routing: for a local job `no_pr_no_push`, `nonzero_exit_after_result`, `no_commits_on_branch` and `local_deliverable_*` are class `hold` (`mother_failure_class <reason> <deliverable>`): never reconciled or escalated, held with `resume` / `retry` / `cancel` named; the runner's legacy escalate path skips local jobs; failures where the worker did not finish (nonzero exit with no result, `max_turns`, ...) keep the normal policy. Adherence review still runs, judging the final result and the artefacts the plan names; a failed review (first or second) holds the job `awaiting` / `adherence_blocked` with the notes as `.question` and an `awaiting_input` event carrying `notes` and `summary`, and never starts `cody_rework` on its own. Teardown proceeds for a succeeded local job (`proceed:local_deliverable`), `--depends-on` treats it as satisfied, and the worker-mode finalize needs no remote commit for it. Gates and the review wave are skipped for local jobs. Plans without the key are unchanged (no new job field). Tests: `tests/deliverable_local.bats`.
- **The worker-mode PR checks run as three shards, and `ci-ok` proves every test file ran.** `bats (worker mode)` ran its 12 files one after another and set the workflow's wall time (about 20 min). It is now `bats (worker mode k/3)`, split by the same greedy LPT and `shard-weights.tsv` as the Linux shards (`test-shards.sh worker-assign` / `worker-check`; `run-tests.sh --worker-shard k/3`). `ci-ok` is now `scripts/ci-ok.sh`: it fails on any job result other than `success`, a missing job, or (from the shards' timings artifacts, `test-shards.sh verify-ran`) a file that did not run exactly once. A shard with no files now fails instead of passing. Shard weights were refreshed.
- **A queued adherence rework is dropped once its PR is merged or closed, and a failed review is surfaced.** A failed first review re-queued the job `ready [cody_rework]`; if a human merged the PR meanwhile, dispatch still started Cody on the dead branch. `_dispatch_ready_jobs` now checks the PR (`_gh_pr_field`) before starting a `cody_rework` job and a rate-limited sweep (`MOTHER_REWORK_SWEEP_INTERVAL`, 60s; test entry `mother-runner --rework-sweep-tick`) does the same for reworks waiting behind concurrency. A `MERGED`/`CLOSED` PR moves the job to `succeeded` (activity cleared, `adherence_status: rework_dropped`, never re-reviewed) and emits `adherence_rework_dropped {reason: pr_merged|pr_closed, pr_url, verdict, notes}` from the last `adherence_reviewed`. `gh` missing or failing fails open (dispatches as before). The `ready` event after a failed first review now carries `adherence_status` and a `summary` (notes, <= 200 chars), and a second failure emits an `awaiting` event (`reason: adherence_blocked`) with the same, so clients can tell "succeeded" from "succeeded but adherence failed". `mother status <id>` prints an `Adherence:` line.
- **`progress_stalled` no longer fires while the worker is demonstrably busy.** A flat percent is now only a stall when the worker also shows no life: no log line for 20 min (`why: silent`), a single tool call heartbeating past 90 min (`hung_tool`), or no non-heartbeat line for 120 min (`quiet_backstop`); a commit/push on the job branch in the last 30 min counts as life. Flag `detail` gains `why` and `idle_s`; `mother status` says e.g. `no worker activity for 27m in build`. Constants: `MOTHER_PROGRESS_SILENT_MIN_S`, `_TOOL_CAP_S`, `_QUIET_MAX_S`, `_COMMIT_LIFE_S`. The log is tail-read (256 KB) and git is local only; an unreadable log falls back to the percent rule. Observe-only.
- **Heavy slots: heavy local builds take turns.** New `mother heavy <class> [--timeout S] [--note T] -- <cmd>` (also `bin/mother-heavy-slot`) is a turnstile, not a scheduler: `xcodebuild`, `swift test`/`build`, big `cargo` builds and archives queue for a few fixed-index `mkdir` slots per pool (`xcode` 1, shared by the `xcode` and `swift` classes; `rust` 2; `heavy` 2; `MOTHER_HEAVY_*_LIMIT`, `0` = unlimited) under `$MOTHER_ROOT/runner/heavy-slots/`. Waiters are FIFO (tickets), print one `waiting for heavy slot ...` line, poll every `MOTHER_HEAVY_POLL_S` (2 s) and give up after `MOTHER_HEAVY_MAX_WAIT_S` (45 min) with exit 75 without running the command. A slot whose owner pid is dead or reused is reclaimed under a per-pool mutex; a live holder is never removed. Signals are forwarded and the slot released; same-pool nesting runs straight away; an unusable slot tree fails open (one warning, command runs). Local quality gates whose command matches `MOTHER_HEAVY_GATE_PATTERNS` (and `make` targets in `MOTHER_HEAVY_GATE_MAKE_TARGETS`) run through it (`MOTHER_HEAVY_GATES=0` disables); a slot-wait timeout is `unavailable` / `heavy_slot_timeout`, never `failed`. `mother status` (one line, `heavy_slots` in JSON), `mother heavy status` and `mother doctor` show holders and waiters (pure reads); `mother heavy prune` removes only stale entries. Runbook: `docs/runbooks/heavy-slots.md`. The runner loop is unchanged.
- **The hourly archive sweep runs detached and can no longer delay dispatch.** On 2026-11-29 `_maybe_archive` ran `mother archive` inline in the single-threaded loop; `_teardown_drain` re-attempted all 445 pending teardowns (398 blocked on `docker_unreachable`, each with `gh pr view` and a fresh `docker info`), hit the 300 s `MOTHER_ARCHIVE_TIMEOUT` watchdog twice in a row, and a job queued 14 s into a sweep waited ~5 minutes with 4 of 5 slots free. The sweep (then gc) now runs in a detached subshell with its own watchdog; the loop forks it and returns at once, recording its pid in `runner/archive-sweep.pid`. While it is alive no second sweep starts; a finished or stale pid file (dead pid, or a pid that is not a `mother-runner`) is reaped, and one left by a previous runner is cleared at startup. `_docker_reachable` memoizes its result (both outcomes) per process for `MOTHER_DOCKER_PROBE_CACHE` seconds (default 30, `0` disables), so a drain probes Docker once, not once per record. Deferral accounting and what a teardown does with the result are unchanged.
- **A resumed job's old supervisor yields, and every surface says plainly why a job is held or what it is running.** On 2026-11-28 a `mother resume` landed while the paused run's supervisor was still in its post-run checks: the old supervisor saw `ready`, ran the repo's gates on a job the operator had resumed, and would have made the terminal `succeeded` transition from `ready`, losing the operator's `pending_answer`. `mother list` meanwhile said `ready [gating] [WAIT next]` and `mother status` said `Waiting: next to start` for 40+ minutes. Now `mother-run-job` records `.resume_count` at start and, when it changes with the job back in `ready`/`queued`, does not gate, review or transition: it records a `paused` usage row, emits `supervisor_yielded` and exits, leaving `pending_answer` for the resumed run (`_run_heading_for_success`, `_gates_still_ours`, the post-run block and the final stale-supervisor guard all check `_run_superseded_by_resume`). `limiter.wait` is dropped on every transition to `running` and on `mother resume`; `mother resume` notes a still-winding-down supervisor. `mother-limiter` `actual_wait` gains `drained` and `supervisor_wait` (dispatch order: dep_wait, backoff, drained, ratelimit_paused, quota_over_cap, supervisor_wait, low_disk, concurrency_full, next), and `dispatch-last.json` gains `supervisor_wait: [ids]`. New `lib/status_line.sh` derives one plain line per job from live facts (`held: <reason> since <time>`, `running: <what>, <duration>`, `waiting: next to start`) for `mother list` (new `STATUS` column; the `[WAIT <code>]` suffix is gone), `mother status <id>` and, as additive `status_line` / `status_facts`, the JSON of both commands and the broker (via `runner/status-lines.json`, refreshed every `MOTHER_STATUS_LINES_INTERVAL`, default 15 s). While gates run, the job carries `gates_live` and `mother_gates_run` writes `crew/<id>/gates/<attempt>/current.json`. A supervisor that outlives its job's non-`running` state by more than `MOTHER_SUPERVISOR_OUTLIVE_WARN_S` (600 s) is flagged in the line and as the new `supervisor_outlived` needs-attention item. `mother status` text sorts needs-attention items newest first and folds Docker-unreachable teardown stalls and stale open PRs into one counted line each; `mother status --all` shows every item (`--format json`, `attention.json` and `⚑N` are unchanged). `mother resume --skip-gates` (owner-only, refused for enforced gates and with `--option`) skips the gates for the next run once. The supervisor-liveness helpers moved into `lib/state.sh` as read-only `mother_supervisor_pid_for_job` / `mother_job_is_leased`.
- **Failover and resume: a worker that stops never loses the job's work (cluster P1-6).** Worker mode only (`MOTHER_DISPATCH_MODE=worker`; legacy takes no checkpoint and pushes no `refs/mother/*` ref). The worker daemon runs `mother checkpoint take <job> --ship` for each live lease every `mother checkpoint interval` (new subcommand; 120 s, `MOTHER_TEST_CHECKPOINT_INTERVAL_S` below the 30 s floor only under `MOTHER_TEST_ROOT=1`): the wip commit is pushed (fenced) to `refs/mother/wip/<job>`, and the transcript delta, manifest and a `checkpoint.taken` op go into the job's ordered outbox. `mother-run-job` calls `_ckpt_final` before every exit and every awaiting/terminal state write (succeeded, failed, cancelled, `mother await`, cost cap, quota pause, limiter park, gate/review holds) and at phase boundaries; `mother await` checkpoints before it writes `awaiting`; SIGTERM stops claude, takes the final checkpoint and exits with the job still `running`. `coord_apply.sh` applies `checkpoint.taken` (reassembled, sha-verified transcript under `checkpoints/<job>/transcript/`, `index.jsonl`, and `latest.json` only for a pushed checkpoint with a verified transcript). **A lost lease (or one released while still `running`) is resumed, not failed:** `worker_lost` event, then the job goes `ready` with `resume_from` in the next lease offer (`lost_work_s` = last heartbeat minus checkpoint time, bounded by interval + 60 s); the new supervisor restores into `<worktree>-e<epoch>` (`mother checkpoint restore`) and re-enters the same Claude session (`templates/resume-elsewhere.md`; a loss during gates or the review wave re-runs that step); `resumed_from_checkpoint` records it and `mother status <id>` renders the timeline. No restorable checkpoint (`no pushed checkpoint`, `wip ref missing on remote`, ...) fails the job `no_checkpoint_restorable`; `MOTHER_WORKER_RESUME_MAX` (3) losses fail it `worker_resume_exhausted`; both route as `hold`, never as an escalation into a fresh run. A fenced worker (`salvage` control frame, workerproto additive) stops its supervisor and pushes `refs/mother/wip-salvage/<job>/lease-<epoch>`; the coordinator audits it and the runner emits `worker_salvaged`. SIGTERM to the worker daemon stops its supervisors, ships their final checkpoints and releases the leases (`worker_stopping`). Wire additions (additive): `salvage` control frame, `lease.offer.applied_seq` (a new lease numbers its ops after what the coordinator applied and drops its predecessor's unshipped ops). `docs/runbooks/cluster-p1-burn-in.md` is the owner's burn-in and live kill test; `tests/failover_resume.bats` is the exit evidence (kill -9, SIGTERM, every exit path, fenced zombie, coordinator absence). P1-5's interim `failed worker_lost` is gone.
- **`MOTHER_DISPATCH_MODE`: the runner as a coordinator (cluster P1-5).** `legacy` (default, unchanged) forks `mother-run-job` per job; `worker` makes `mother-runner` supervise `mother-coord` and the laptop's own `mother-worker --id local` (nohup, pidfiles `runner/coord.pid` / `runner/worker-local.pid`, doubling restart backoff; worker root `${MOTHER_WORKER_ROOT:-~/.mother-worker}/local`) and hand jobs over with `runner/dispatch/<job>.json` after the same `running` transition and events. Env, then `config.env`; anything else is `legacy` plus a stderr line; published as `dispatch_mode` / `dispatch_mode_source` in `effective-config.json`. A job's `dispatch_via` (`mother add --via-worker`, plan key `via_worker: true`, or `"legacy"`) overrides the mode per job (burn-in and escape hatch). Slots count leases (`offered`/`active`) and pending dispatch requests; `dispatch-last.json` gains `leased` and `mode`; `_drain` stops the coordinator but not the worker (jobs survive a runner restart). The quota pause walks leased jobs too (the coordinator's downlink carries `pause_requested` and `.hold`). **Success is derived, never replayed:** a lease released as `succeeded` is finalized by `coord_apply.sh --finalize`, which verifies the job's final commit is on the remote branch (the pr-detection-hardening helper `mother_remote_contains_commit`; a `no_pr` job with no PR url needs no remote check) and writes `succeeded`, else fails the job `unpushed_commit` with a needs-attention item and an audit line. A lost lease on a `running` job fails it `worker_lost` (interim until P1-6). New: `mother workers [--json]`, `worker:` / `waiting:` lines in `mother status <id>`, the dispatch mode in `mother status` and `mother doctor`, `record-contract-fixtures.sh --dispatch worker`, a `bats (worker mode)` CI job over `tests/worker-mode-files.txt`. Faster worker-mode writes: `_iso_now` no longer execs perl under bash 5, the outbox emit builds op lines without a jq and a temp file, and the replay (`coord_apply.sh`) spends fewer processes per op.
- **`mother-coord` and `mother-worker` (cluster P1-4).** The two ends of the worker protocol on a local Unix socket (`runner/worker.sock`, 0600, same-uid peer check that fails closed). `mother-coord` leases jobs named by `runner/dispatch/<job>.json` to a connected worker with a free slot, records `runner/leases/<job>.json`, applies shipped ops with `lib/coord_apply.sh`, appends the log by offset, fences stale frames (`refuse{fenced}` plus `runner/leases/audit.jsonl`), declares a lease `lost` only after the TTL of its own uptime (`runner/leases/<job>.lost`; `MOTHER_LEASE_TTL_S`, default 180) and sends cancel/pause/hold/release, `sync.job` and `sync.file` back down with persisted, redelivered commands. `mother-worker --id --root --coord-sock --slots` runs `mother-run-job` per lease in worker mode, ships its outbox and log with exactly-once resume from the coordinator's `welcome`, re-adopts live supervisors after a daemon restart, releases a lease only once drained, and stops a fenced job (SIGTERM, SIGKILL after 10 s). Nothing in `mother-runner` uses them yet (P1-5). Build with `scripts/build-broker.sh`; bin shims `bin/mother-coord` and `bin/mother-worker`; `mother-coord --status-json` for P1-5's `mother workers`.
- Wire additions inside `data` (additive, v1): `hello.slots`, `welcome.jobs[{job, lease, epoch, applied_seq, wire_seq, log_offset}]`, `lease.offer.repo_path`, and on op frames `oseq` (the outbox seq) and `oskip` ([from,to]: ops consumed without being sent). `LeaseTable.ExpireTTL` is `Expire` with a configurable TTL. See `docs/worker-protocol.md` section 14.

## [0.7.0] - 2026-11-06

- **Limiter boundary holds (L4).** Under `enforce`, a running job the limiter wants to yield is held at its next boundary instead of being cut off. The runner writes `runner/<id>.hold` (`{code, reason, since}`) for each running job in the state's `would_hold` (distress excess, personal before company, newest first) and non-advisory `would_preempt` (personal only), never for a job that is cancelled, has a final result, or is not running; `force_start` jobs are exempt from interactive pre-emption only. A new PreToolUse hook (`hooks/mother-limiter-hold.sh`, fail-open, no `jq` on the fast path) parks the worker before its next tool call; the supervisor also waits before every claude spawn it makes (worker phases, gate-fix, rework, review-wave lenses and adherence). Events: `held`, `hold_released`, `paused_for_limiter`, `hold_giveup_deferred`. A hold past `MOTHER_LIMITER_HOLD_GRACE_S` (600) whose log has been quiet for `MOTHER_LIMITER_QUIET_S` (30) parks the job `awaiting` / `limiter_hold` and stops the parked worker; the runner resumes it with its session (`--resume`) once the limiter admits it (`auto_resumed {reason: limiter_admitted}`), never while the old supervisor is alive. No push notification for `limiter_hold`.
- Under enforce, the quota gate's mid-flight pause no longer kills a worker mid-request: it writes a `quota_*` `.hold`, keeps `auto_resume_at`, and after the grace period the supervisor parks the job with that `paused_reason`, which the existing auto-resume releases. Observe/off mode is unchanged (`pause_requested` kill path).
- Leaving enforce, or a stale/faulted limiter, removes every `.hold` within one runner tick (bet B6). Jobs parked as `limiter_hold` are candidates in the limiter's admit list.
- When the limiter mode is not `off`, every job now gets a job-scoped `--settings` file carrying the hold hook (a no-op while no `.hold` exists), so a switch to enforce reaches already-running workers. `MOTHER_LIMITER_MODE=off` writes none for uncapped jobs.
- `mother status <id>`: `⏸ [HELD <code>] <reason> (at boundary since 3m; gives up worker after 10m)`; `mother list`: `[HELD]`. Broker: `paused_for_limiter` folds to `awaiting`; `held` / `hold_released` are `activity` events. Core: running rows carry a `hold {code, reason}`; `mock_claude` gained an opt-in turn mode (`MOCK_CLAUDE_TURNS`).

## [0.6.0] - 2026-11-06

- **Limiter enforcement (L3).** `mother limiter mode [observe|enforce|off]` (human-only: refused from a worker, audited in `limiter/mode-audit.jsonl`, refusals in `mode-refusals.jsonl`) lets the backpressure limiter control admission of NEW work. Default stays `observe`; `MOTHER_LIMITER_MODE=off` is still the kill switch and `enforce` is never read from the environment. Under enforce, `_dispatch_ready_jobs` starts jobs from the limiter's ordered `admit` list (`state.json`), bounded by `min(MOTHER_CONCURRENCY, allowed)`, and the fixed rate-limit pause is replaced by the limiter's backoff. The quota-gate cap, low-disk guard and supervisor check are unchanged. A stale or faulted limiter falls back to today's dispatch and raises `limiter_fault`. Running jobs are not touched (L4).
- The core's `admit` list is cumulative (each admitted job adds its burn before the next is judged, never more than `allowed - running`); advisory budget holds (gate off / stale feed) are admitted and take a slot. Ready jobs the limiter holds get `limiter.wait` with `source: "limiter"`; decision lines carry `mode: "enforce"`.
- `mother add --priority raise|lower|normal` and `mother priority <id> ...` set `priority_adjust`; raising is owner-only (refused from workers, agent sessions and non-TTY stdin). Event `priority_changed {from, to, by}`.
- Under enforce, a `rate_limited`/`api_overloaded` failure still backs off at the same tier but sets `not_before` only from a server retry-after, and the time-based give-up does not apply (the count-based one does); the event carries `limiter: "enforce"`. Observe/off unchanged.
- Attention: `limiter_fault` (enforce and limiter stale/faulted; `mother ack limiter limiter_fault`) and info-level `limiter_enforcing_gate_off`.

## [0.5.0] - 2026-11-06

- **Limiter surfaces (L2).** The observe-only limiter is now visible. `mother limiter [status] [--json]` prints the limiter block (mode, allowed vs effective concurrency with the backoff/ramp state, fleet burn vs the sustainable rate, the reserve, interactive demand, the last distress and how long ago, and one line per waiting job); `mother limiter signals [--json]` prints the raw per-window values (used %, reset in Central with UTC, pace, sustainable and projected %/min, `k` and samples, fleet burn, reserve, interactive %/h, overage, 1h/24h distress); `mother limiter report [--since 24h|ISO] [--json]` compares would with actual from `decisions.jsonl` (and the `.1` rotation): divergences by type and code, distress per 10 job-hours, 5h exhaustion while admitting, calibration and PASS/FAIL verdicts against the MC-41 targets. `mother status` adds a 2-line summary under `Concurrency:` (and `limiter` in `--format json`); a stale `state.json` or a `limiter-fault.json` reads "limiter: not running (...) — dispatch uses fixed concurrency".
- Every ready/queued job gets `limiter.wait` `{code, reason, source, advisory, would, since}`: what actually holds it today (`dep_wait`, `backoff`, `ratelimit_paused`, `quota_over_cap`, `low_disk`, `concurrency_full`, `next`), written only when the code changes. `mother list` appends `[WAIT <code>]`; `mother status <id>` prints `Waiting: <reason>`.
- Broker: the subscribe snapshot carries `limiter` (omitted when `mother limiter status --json` fails), hello advertises the new `limiter` category, and a block watcher (shared with `quota`, `MOTHER_BROKER_LIMITER_SEC`, default 15) publishes a `limiter` event only when the block's content changes (`age_s`, `last_distress.ago_s`, `concurrency.detail` and waiting reasons are ignored). Golden fixture `tests/fixtures/limiter_block.json` (Nostromo vendors it; additive changes only). The contract fixtures gained the `limiter` capability and snapshot key.
- `mother-limiter status --json` now prints the block; the old `{mode, age_s, state}` shape is `status --raw`. The tick also writes `limiter/distress.jsonl`, and each decision line gained `actual.ceiling` and `window {used_pct_5h, gate}` (a spawn now always produces a decision line). Runbook: `docs/runbooks/limiter-validation.md`. Dispatch is unchanged.

### Fixed

- **Backups review fix-ups.** Documented the restore gap: a job archived after the last archive tarball (up to 24h under `--auto`) is in neither the newest state backup nor its paired archive, so restoring the newest backup drops it (an older retained backup still has it). `mother backup restore` now prints a `note:` when the paired archive tarball is over 1h older than the state backup, and `mother doctor` / `backup list --summary` show the newest archive backup's age.
- "Written in the last 24h" is now recorded at write time in `$MOTHER_ROOT/backups-written.log` (7 days kept) instead of summed from files left on disk, which under-reported by about half after prune; it falls back to an `(estimated)` on-disk figure when the log is empty.
- `MOTHER_BACKUP_WARN_GB` must be a non-negative decimal number (`.` falls back to 5); prune removes orphaned hidden `.mother-*.tmp.<pid>` files (dead pid, over 1h old) left by a killed tar.
- Note: up to about 15 archive tarballs (about 160 MB each, about 2.4 GB) can be retained when `archive/` changes daily, so the steady-state estimate is 3-4.5 GB.

## [0.4.0] - 2026-11-06

- **Backpressure limiter, observe-only (L1).** A central limiter now runs on every runner tick (`MOTHER_LIMITER_INTERVAL`, 10s, under a `MOTHER_LIMITER_TIMEOUT` watchdog) and computes what it *would* admit, hold or cut: budget pace per window with a 15% 5h interactive reserve, interactive-demand detection, a calibrated %-per-USD factor `k` (25th percentile, 12+ samples), distress backoff (halve on a 429/overload, +1 per calm period) and a ramp after a window reset. It changes **no dispatch behaviour**. Output: `$MOTHER_ROOT/limiter/state.json`, `limiter/decisions.jsonl` (would vs actual, with `divergence`), and `runner/dispatch-last.json` written by each dispatch pass. `lib/limiter_core.py` is the pure control law (no I/O, `now` is a parameter); `bin/mother-limiter` is the I/O shell (`tick`, `status --json`, `estimate`, `classify`). A hung or failing tick writes `runner/limiter-fault.json` and dispatch carries on. Overage-only `rate_limit_event`s and `api_retry` with a null `error_status` are not distress.
- `mother add` records `.data_class` (`company` for a Carefeed origin, a `MOTHER_PHI_REPOS` repo or a `MOTHER_COMPANY_REPOS` repo; else `personal`) and `.limiter.estimate` (expected USD/min from same-repo, same-actor history, else the fleet 75th percentile, else `MOTHER_LIMITER_DEFAULT_BURN_USD_PER_MIN`). Ready/queued jobs also get `.limiter.would`. Kill switch: `MOTHER_LIMITER_MODE=off`. Plugin version 0.4.0.

## [0.3.14] - 2026-11-04

- **State backups no longer churn ~14 GB of disk a day.** The runner wrote a full ~146 MB `mother-state-*.tar.gz` every 15 minutes (96 kept) even though almost nothing changed. Now: `mother backup now --auto` (what the runner calls) skips the state tarball when a change fingerprint (`$RUNNER_DIR/last-backup.sig`; `cursors/` by count and size only, `attention.json`/`rate-limits.json` excluded) is unchanged, logging `unchanged, skipped`, but still takes one every `MOTHER_BACKUP_MAX_AGE` (6h) and still prunes. `archive/` moves to its own `mother-archive-<ts>.tar.gz`, written only when it changed and at most every `MOTHER_BACKUP_ARCHIVE_INTERVAL` (24h); restore of a state tarball also restores the matching archive tarball, and legacy single-file backups restore unchanged. New defaults: `MOTHER_BACKUP_INTERVAL` 900 -> 3600, `MOTHER_BACKUP_KEEP_HOURS` 24 -> 12, `MOTHER_BACKUP_KEEP_DAYS` 30 -> 14 (explicit values in `config.env` still win). Prune never deletes the newest state or archive backup. `mother backup list` gains a summary and `--summary`; `mother backup list --summary` and `mother doctor` show count, total size, newest age and bytes written in the last 24h, and warn above `MOTHER_BACKUP_WARN_GB` (5). Plugin version 0.3.14.

### Changed

- `mother add` refuses a plan whose first non-empty line is not an ATX heading (`# Title`), naming the offending line, so a note above the title can no longer become the job/PR title. `--title` bypasses the check. The title now comes from the first non-empty line.

## [0.3.13] - 2026-11-02

- **Quota gate: third review round.** `scripts/record-contract-fixtures.sh` unsets the ambient identity variables (`MOTHER_ORIGIN_SESSION`, `CLAUDE_SESSION_ID`, focus tags) so a recording made from a Claude session no longer embeds that session in `origin.session`; fixtures re-recorded (`origin.session` is `""`) and byte-identical across runs. Real portability bug fixed: `_file_mtime` ran BSD `stat -f %m` first, which on GNU/Linux means "filesystem status" and prints junk before failing over, so the quota feed age and lock age were garbage on Linux; it now tries `stat -c %Y` first (this was why the Go quota watcher test could not read the quota block on the CI runner). `quota-gate` is still always denied by the broker where the peer pid cannot be read (everything but darwin); documented in `peerguard.go` / `peer_other.go`. `mother ack quota ...` now refuses a caller inside a worker (same check as the switch: `MOTHER_JOB_ID` set even empty, or a `mother-run-job` ancestor), logs the refusal to `quota-gate-refusals.jsonl` and records successful acks with their source in `quota-gate-audit.jsonl`. The ancestry check fails CLOSED when `ps` cannot be run or parsed. The dispatcher skips (rather than stops at) a ready job whose old supervisor is still alive, and a parked or ready job held back that way gets a `quota_release_waiting_on_supervisor` event (at most one per `MOTHER_SUPERVISOR_WAIT_NOTE_S`, default 600). A supervisor entry older than `MOTHER_SUPERVISOR_STALE_S` (900) whose pid is no longer a `mother-run-job` process (pid reuse) is cleared. Withdrawing a quota pause request now takes the job lock. Documented the accepted lock-takeover window.

## [0.3.12] - 2026-11-02

- **Quota gate: second review round.** Releasing a quota-parked job now waits until its old supervisor has left `CHILDREN_DIR`, `_spawn_job` refuses to start a job whose old supervisor is alive, a gate flipped open withdraws unacted `pause_requested`, and `_maybe_pause_running` re-checks the switch before each pause, so a pause in flight plus `mother quota off` can no longer produce two supervisors on one worktree. `off_until_reset` with no usable reset (none known, expired, stale feed, or further out than now + 7d + 1h) is refused (`no_reset_known`; CLI exit 3, broker error code `no_reset_known`) instead of silently becoming `off`; the broker ack's `state` is the stored state read back, with the CLI's note as `note`. While the gate is `off` or `off_until_reset` a `quota_gate_off` needs-attention item is raised (`mother ack quota quota_gate_off`; the ack lapses when the state changes). `mother quota on|off|off-until-reset` refuses a caller with `MOTHER_JOB_ID` set (even empty) or with a `mother-run-job` ancestor, logging the refusal to `quota-gate-refusals.jsonl`; `--source` accepts only `cli` or `broker:<token>`; the broker denies `quota-gate` when it cannot identify the peer. Feed-path overrides (`MOTHER_BISHOP_POSTURE_FILE`, `MOTHER_RATE_LIMIT_CACHE`) are honoured when choosing `until` only under `MOTHER_TEST_ROOT=1`. The quota watcher ignores the ticking `feed_age_s`. A stale `quota-gate.json.lockdir` (dead owner, or older than 30 s) is taken over; the daemon's expiry flip waits at most ~0.25 s and fails closed (gate on). Released-job text and the `auto_resumed` event (`reason: gate_off|window_reset`) say why; a feed file with a future mtime is not fresh. Contract fixtures re-recorded; `feed_age_s` is normalised so recordings are byte-identical.

## [0.3.11] - 2026-11-02

- **Quota gate review fixes.** `mother quota off` / an in-force `off_until_reset` now releases jobs parked with `paused_reason: quota_*` on the next tick instead of waiting for `auto_resume_at`. A feed window with no numeric usage (string, null, missing) makes that source unusable (falls to the cache, then `none` + `quota_feed_stale`) rather than reading 0%. Epochs (`until`, `resets_at`) are truncated at read and write so a float can't leave the gate stuck off. The switch's read, compare and write run under one lock, and the automatic expiry flip only applies if the switch is still the expired `off_until_reset` it saw, so concurrent evaluators write one audit line and an explicit `off` is never overwritten. Re-issuing `off-until-reset` refreshes `until` to the earliest future reset (a stale `until` is replaced, or becomes plain `off` with a note when no reset is known). A non-numeric cap (`90%` is accepted) falls back to 90 and sets `cap_invalid: true` in `quota status --json`. Broker: the `quota` block is published as a `quota` event whenever it changes (polled every `MOTHER_BROKER_QUOTA_SEC`, default 15), and the CLI call behind it has a 5 s timeout. `mother ack` treats `quota_feed_stale` specially only as `mother ack quota quota_feed_stale`.

## [0.3.10] - 2026-11-02

- **The quota gate reads Bishop, is loud when its feed dies, and has a three-state switch.** The gate only read `rate-limits.json`, which only an interactive statusline writes; it went stale on Oct 27 and, because a missing or stale feed meant "no gating", never paused anything while the weekly window sat at 100%. It now reads Bishop's `~/.claude/budget-posture.json` first (`MOTHER_BISHOP_POSTURE_FILE`; per-window `used_pct` or `used_percentage` and `resets_at`) and falls back to the old cache only when Bishop's file is missing, unparseable or has `stale_input: true`. A source whose file mtime is older than `MOTHER_QUOTA_FEED_MAX_AGE_S` (1800) is not used. With no fresh source the gate still does not block, but the daemon raises a `quota_feed_stale` needs-attention item (acknowledge with `mother ack quota quota_feed_stale`; cleared when a feed is fresh again). An expired `resets_at` still counts as 0%; caps are unchanged (90% each). New switch in `$MOTHER_ROOT/quota-gate.json` (`on` by default and for a missing or corrupt file; `off`; `off_until_reset`, which passes until the earliest 5h/7d reset known when it was set, then flips back to `on` at the next evaluation, logged and appended to `quota-gate-audit.jsonl`; with no known reset it becomes plain `off` and says so). `_quota_gate_set` (`lib/state.sh`) is its only writer. New CLI `mother quota status [--json] | on | off | off-until-reset`; `status` shows state, source, feed age and each window's used %, cap and reset (Central time, UTC in parentheses). Broker: the subscribe snapshot gains a top-level `quota` block (`{gate, until, changed_at, changed_by, source, feed_age_s, stale, windows}`), and a new `quota-gate {state, origin}` command (on, off, off_until_reset; anything else is `malformed`) calls the same CLI path and is audited as `broker:<origin>`; the shape is pinned by `tests/fixtures/quota_block.json` for Nostromo. Deployment: pull the plugin, rebuild the broker, and restart the runner and broker (by the user).

## [0.3.9] - 2026-11-01

Release bump: the plugin cache is keyed by version, and 0.3.8 predates the changed `hooks/mother-inject.sh` (#101), so `claude plugin update` reported "already at the latest version" while `mother status` kept warning `plugin_cache_stale`. Contents of this release: the entries below (origin focus hook change, posture labels, rate-limit backoff).

- **Rate limits back off instead of escalating; a 429 can no longer produce a `succeeded` job.** On 2026-10-31 three `api_error_status: 429` results escalated a job tier_0 to tier_2 in a minute at $0, and a second job was then "reconciled" onto a PR that already existed and ended `succeeded` having done no work. `mother-usage classify-exit` now classifies by status when there is a result event: 429 `rate_limited`; 529, 503 and any other 5xx `api_overloaded`; 402, or a billing body with no status or a 400, `billing`; 401/403 `auth_error`; anything else stays `api_error`. The output gains `retry_after_s` (from `retry_after_s` / `retry_after` / `retry-after` or a `retry-after: N` in the result text, only from an event that carries an `api_error_status`; free text in a log tail never sets a wait) and `result_is_error`; the no-result-event text matches are unchanged. New failure class `backoff` (`rate_limited`, `api_overloaded`): `mother route-failure` puts the job back to `ready` (or `queued`) at the **same** tier, leaving `current_tier`, `escalation_count`, `retry_count` and `auto_retry_count` alone, with `.not_before` (epoch seconds) = now + the `retry-after`, else `30 s * 2^backoff_count` capped at 300 s plus up to 20% jitter; `.backoff_count` and `.backoff_first_at` are kept and a content-free `failure_routed {action: "backed_off", reason, delay_s, backoff_count}` is appended. `billing` and `auth_error` are held at once. The dispatcher skips a `ready` job before its `not_before`; `mother list` shows `[BACKOFF 2m]`, `mother status <id>` a banner. A `rate_limited` backoff from a real API error result (`api_error_status` present; a text-only match backs off just that job) also extends `$MOTHER_ROOT/ratelimit-until` (max of itself and the job's `not_before`): the runner starts no new worker before it, and adherence and lens / pipeline reviewers wait on it (a rate-limited reviewer is an `error`, never a pass; an adherence review that hit a 429 gives its per-SHA run back). After `MOTHER_BACKOFF_MAX_S` (900 s) of backing off the job is held `awaiting` / `operator_hold` (`backoff_exhausted`) with a Mother-written question and a `backoff_exhausted` decision; `mother resume <id> go`, `retry` and `escalate` clear `not_before` and `backoff_*`, and so does a successful end or a run that gets `MOTHER_BACKOFF_CLEAR_TURNS` (5) real assistant turns through (`backoff_cleared`); `MOTHER_BACKOFF_MAX_COUNT` (10) caps consecutive backoffs before the give-up hold, and a `ratelimit-until` / `not_before` more than `MOTHER_BACKOFF_RETRY_AFTER_MAX_S` out is treated as expired. No question, event or hold detail written by this routing carries the worker's tail excerpt. Success now means work happened: `mother-run-job` fails a run (exit 0 or reaped after its result) whose own result event carries an `api_error_status`, with the classified reason; route-failure never reconciles a `rate_limited`, `api_overloaded`, `billing` or `auth_error` job; and where it does reconcile (`no_pr_no_push`, the legacy escalate path) it adopts an existing PR only when HEAD moved past the run's starting head (`current_run.head_sha_at_start`, else a commit past `base_sha`) (else `reconcile_skipped {reason: "no_new_commit"}`; a work_dir that is not a git repo behaves as before). `mother retro` gains a `backoffs` table per repo (jobs backed off, backoffs, median wait, give-ups). Kill switch `MOTHER_BACKOFF_ENABLED=0` restores the old routing (rate limits and the rest escalate). Env: `MOTHER_BACKOFF_BASE_S`, `MOTHER_BACKOFF_CAP_S`, `MOTHER_BACKOFF_JITTER_PCT`, `MOTHER_BACKOFF_MAX_S`, `MOTHER_BACKOFF_RETRY_AFTER_MAX_S` (3600, ceiling on a server-given retry-after), `MOTHER_REVIEW_RATELIMIT_RETRIES`. A reconcile refused for "no new commit" while the branch has an open PR (so escalation refuses too) is held as `no_new_commit` rather than left failed. Deployment: pull the plugin, then restart the runner (`mother daemon stop` / `start`, by the user) because the dispatcher changed; no broker rebuild (no Go changes).
- **Fix: posture bias works again with Bishop's renamed labels.** Bishop's posture labels became `Pump the brakes | Ease up | Cruise | Push | Put the hammer down` on 2026-05-16, but Mother only matched the old four, so every call fell through to `normal` and the bias was a silent no-op. New `_normalize_posture` (`lib/state.sh`) maps them (`Pump the brakes` -> `conservative`; `Ease up` and `Cruise` -> `normal`; `Push` -> `elevated`; `Put the hammer down` -> `flush`; legacy labels unchanged; empty -> `normal` silently; other unknown values -> `normal` with one sanitized, 40-character stderr line). `Ease up` is `normal` on purpose: Bishop describes it only as "consider lighter model selection", while `conservative` also clamps to tier_0, skips non-mandatory lenses and limits enforce gates to one attempt; to reverse, move `"ease up"` into the conservative arm of `_normalize_posture`. Deployment: pull the plugin; restart the runner (posture is read at spawn).
- **Origin focus on `mother add` (MF0).** A job now records the Nostromo focus it was enqueued from: `origin.focus` (`--origin-focus`, else `MOTHER_ORIGIN_FOCUS`, `NOSTROMO_FOCUS_TAG`, `NOSTROMO_PTY_ID`; must match `[A-Za-z0-9._-]{1,128}`, otherwise dropped with a warning and the job still queues) and `origin.focus_name` (`--origin-focus-name` / `MOTHER_ORIGIN_FOCUS_NAME`, control characters stripped, 120-character cap, stored only alongside a focus). `mother events` adds `origin_focus` to events of such jobs, and the `UserPromptSubmit` hook skips the current focus's own jobs (`NOSTROMO_FOCUS_TAG`) so a focus is not told about work it queued itself. Archived jobs lose `origin_focus` (the archive record is not consulted). The events path reads title and focus with one `jq` per job. Test env setup now unsets the focus variables. Deployment: pull the plugin; no broker rebuild.
- **Skill: say what to do when `$CLAUDE_SESSION_ID` is unset.** The `mother` skill already promised that `origin.session` is auto-captured from `$CLAUDE_SESSION_ID`, but Claude Code gives the session id to hooks and does not export it to the Bash tool, so jobs queued from such a session were recorded with an empty `origin.session`. The skill now tells the agent to check, to pass `--origin-session <id>` when it is empty, where its own id comes from (the UUID naming its transcript and tool-results directory, never "the most recently modified transcript"), and to say so rather than invent one when it cannot. Docs only; the CLI is unchanged. The root fix is outside this repo: a `SessionStart` hook that appends `export CLAUDE_SESSION_ID=<id>` to `$CLAUDE_ENV_FILE`.
- **Archie knows the plan features Mother now reads.** `plugins/mother/agents/archie.md` documents the optional `lenses: {add, remove}` and `gates: {max_attempts}` keys in a plan's `suggested_config` block (they only act in a repo with `.mother/crew.yml`), `expect_branch_mismatch` / `no_pr`, the bold-ID acceptance-criteria form that seeds the progress checklist, Mother's progress/ETA as an estimate check, and the 200-character rationale limit.
- **GitHub Actions CI with a required `ci-ok` check.** New `.github/workflows/test.yml` runs the full suite on every PR and push to `main` (and `workflow_dispatch`, with a `runner` input to probe Linux): a `go` job (gofmt, `go vet` native and `GOOS=darwin`, build, `go test`, on ubuntu), a `shard-plan` coverage guard, `SHARDS=5` bats shards on `macos-15`, and `ci-ok`, the single required check (green only if every upstream job succeeded). New `scripts/test-shards.sh` (`list`, `assign`, `pick`, `check`, `weights`, `lanes`) assigns test files to shards by greedy LPT over `tests/shard-weights.tsv` (bash-3.2-safe; files without a weight get the median; `check` fails on a file in zero or two shards, a `*.bats` in a subdirectory, or an invalid quarantine/allowed-skip row). `scripts/run-tests.sh` is rewritten: no args runs the Go half and all bats and **both always run** (`go: PASS|FAIL` / `bats: PASS|FAIL`, non-zero if either fails, fixing a Go flake hiding the bats result); `--go-only`; `--shard N/M`; positional `.bats` files for targeted runs; other args pass through to bats. It always rebuilds the broker (a failed build fails the shard, never skips), runs bats per file with per-file TAP and `timings.tsv`, and honours `MOTHER_TEST_LANES`. Flaky tests are listed in `tests/quarantine.tsv` (each with a `flaky-test` issue): a failing quarantined test is re-run once, alone, and a retried pass emits a `::warning::`; any other failure is red with no retry. `MOTHER_TEST_STRICT_SKIPS=1` (set in CI) fails a shard on any TAP skip not in `tests/ci-allowed-skips.tsv`. Every shard asserts `~/.mother` and the `MOTHER_ROOT=/nonexistent-guard` path never exist. `broker/eventsource.go` is now gofmt-clean (whitespace only) and the hard-drop-ceiling Go test's deadlines were widened (2s to 10s, 5s to 15s). `CLAUDE.md` "Tests" and `templates/preamble.md` tell workers and reviewers to run only targeted tests locally and rely on CI for the full suite.
- **Recorded client-contract fixtures and a contract audit (HC-16).** `tests/fixtures/contract/{gates_fix_pass,lens_wave,gate_hold_answered}.ndjson` are now recordings of real runs, written by the new `scripts/record-contract-fixtures.sh` (temp `MOTHER_ROOT`, scripted `claude`/`gh`/`rwx`, the real broker, `mother add`, `mother-run-job`, `mother-usage progress-tick` and a broker `answer {option: "resume_with_guidance"}` → `mother resume --option`; every category including `progress`; ids, timestamps, shas, paths and volatile numbers normalised so a re-recording is byte-identical). `contract.bats` gains: the recordings validate, the committed files equal a fresh recording, a reconnect snapshot carries `gates`/`review_wave`/`progress`/`decision`/`attention_reasons`, `mother list`/`mother status --format json` equal the broker's `query.get`/`query.list`/snapshot for the same job, a PHI repo's recordings contain none of the seeded sentinel text (gate output, findings, claim quotes, checklist text), a subscriber limited to the pre-Phase-1 categories sees no `progress` events and every pre-existing job key keeps its type, timestamps are monotonic per stream, and `query.get`/`query.list` carry the `.progress` overlay. `contract-check.sh` now also checks `attention_reasons[{reason, since, acked}]`, the `progress.stage` enum and that `progress.label` is the Mother-rendered line. `docs/design.md` documents `attention_reasons` (prefer it over `attention`), the inner shapes of `.progress` (`label` is the display line and its composition rule; `signals.gates`, `signals.checklist`, `flags[]`), `gates.mode`/`review_wave.mode` vs `crew.gates.mode`, and that `decision.options` are objects while `decision_opened.options` are bare ids. Fix: the broker's `attention_reasons` now includes the progress-owned `flags[]` (`progress_stalled`, `burn_ahead`), so it equals `mother list --format json` for a flagged job.
- **Review wave before the PR is presented (HC-14).** In a repo whose crew snapshot has a `lenses` section (and `MOTHER_LENSES_ENABLED` is not `0`), `mother-run-job` runs a review wave on the gated commit after the gate step and before `gh pr ready` (HC-08's call moved after the wave). Adherence (`mother adherence-review <id> --pre-ready`) and every lens `crew_config.select` picks (`mother review-lens`, the remaining lens budget split evenly, floor $0.50) start together; each reviewer's state, finding counts, cost and examined count land in `.review_wave` as it finishes; `mother merge-findings --wave` merges them. `findings_exit_decision` on the blocking findings plus the adherence verdict decides: blocking redd/cody/marty findings (or adherence `fail`) resume the worker's own session with them (`activity: review_rework`, `run_kind: "review_rework"`, refuted findings never included), then the PR url is re-finalized, the gates re-run and the next cycle starts, up to `crew.lenses.cycle_cap` cycles per run, never touching tier or escalation count; a human-blocking finding, a lens error, a second adherence fail or the cycle cap holds the job `awaiting`/`review_hold` with a Mother-written question (per-reviewer counts, no finding text) and a `review_hold` decision (`resume_with_guidance`, `override_open` = review block with the open findings as advisories + `gh pr ready` + succeeded, `cancel`); a clean wave writes a `<!-- mother:review -->` PR-body block (advisories as `- [lens] severity: summary`, refuted count) and marks the PR ready. Observe mode runs and records everything, then ships with no rework, hold or body edit. Under `conservative` posture only mandatory lenses run (phi-security is mandatory in PHI repos). With spend at or over `crew.lenses.budget_usd`, non-mandatory lenses are skipped with reason `budget` and mandatory ones run at $0.50. Events: `review_cycle_started {cycle, reviewers, pending_reviewers, wave: true}`, `lens_skipped`, `reviewed` (including `archie:adherence`), `claims_verified`, `review_cycle_completed {…, coverage_gaps, wave: true}`, `review_wave_completed {cycles, status}`, new `review_rework_started {cycle, session_id, findings}`. `mother list --format json` adds the derived `cycles` array for wave jobs; `mother status` shows `=== review wave ===` (lens states and skip reasons, counts, costs, budget/spend, "over review budget", coverage, claims); `mother retro` adds `review_wave` (per-lens runs, skips by reason, findings by severity, median cost, spend share) and `refuted_claims` (per lens, and refuted findings sent to a worker, which must be 0). `adherence-review --pre-ready` runs on a `running` job, writes the usual `adherence_*` fields with `adherence_reviewed_sha` = the gated head (so the post-PR loop never re-reviews it), keeps its notes in `$MOTHER_ROOT/crew/<id>/adherence/c<N>.json` (not job JSON or events) and exits 0/1/3/2 (pass/fail/fail again/error). The runner's post-PR adherence skips jobs whose wave is `running` or `overridden`. Worker prompts in an enforce-lens repo get `templates/lenses-enforce.md` (open the PR as a draft). Repos without lenses are unchanged.
- Notifications: suppressing awaiting pushes while an `await` subscriber is connected is now opt-in (`MOTHER_NOTIFY_SUPPRESS_WHEN_CLIENT=1`). An `await` subscription does not mean the client shows notifications (Nostromo subscribes but shows none), so the old default silenced Mother whenever Nostromo was open.
- **Enforce-mode quality gates (HC-08).** In a repo whose `.mother/crew.yml` sets `gates.mode: enforce`, the worker is told (new `templates/gates-enforce.md`, appended to the prompt) to open its PR as a draft; Mother converts a non-draft PR back to draft when it captures the URL (`pr_marked_draft`, or `pr_draft_unverified` when `gh` fails). After the worker finishes, `mother-run-job` runs the gate loop: a blocking failure sends a gate-fix turn (gate name, excerpt, hint, `attempt n/N`) to the **same** worker session (`claude --resume`, fresh-session fallback when that can't start), records it as a `runs.jsonl` row with `run_kind: "gate_fix"`, and re-runs the gates, up to `max_attempts` (a plan can only lower it; `conservative` posture allows one attempt). Passed or incomplete gates write an idempotent `<!-- mother:gates -->` block into the PR body (new `lib/prbody.sh`, "Gates incomplete: … did not run" when gates were unavailable, plus `gates_incomplete` attention) and mark the PR ready (`pr_marked_ready`). On exhaustion the branch is pushed if needed (never forced) and the job is held `awaiting`/`gate_hold` with a `gate_hold` decision (`resume_with_guidance` resumes the held session, `escalate` goes one tier up with a fresh session, `override_open` records `.gates.override` and a PR-body note and marks the PR ready, `cancel`) and `decision_awaiting` attention. The loop never changes `current_tier`, `escalation_count` or `retry_count`. `mother status` shows `[GATES-HELD]` (red gates, excerpts, branch, commands) and `[GATES-INCOMPLETE]`; `mother list` shows `[GATES-FIXING]` / `[GATES-HELD]`. The adherence prompt gets a `## Gate results` section, and the runner skips adherence for jobs whose gates are red. A cost-cap flag written while gates are red names them. Pipeline jobs stay observe-only.
- Fix: `gates_lifecycle.bats`' stale-supervisor test now reads the job file through `MOTHER_LIVE_ROOT` (workers no longer get `MOTHER_ROOT`).
- Gates (observe): only `no_pr` jobs skip the `pushed` pre-check; a PR job is gated on its pushed head. The whole gate run is bounded by `crew.gates.budget_minutes` (override `MOTHER_GATES_TOTAL_TIMEOUT_S`); overrunning it records the run as `incomplete`, never passed.

### Added

- **Progress on the statusline and switcher, `progress_stalled` / `burn_ahead` flags, and retro calibration (HC-11).** The statusline segment shows the soonest-ETA running job's figure after the running count (`▶2 (≈60% ~25m)`), read from a sibling `${MOTHER_STATUSLINE_CACHE}.progress` file (`<id>\t<label>`; not written with `MOTHER_PROGRESS_ENABLED=0`); the 6-field cache is unchanged. The switcher gains a progress column for running/awaiting jobs. `progress-tick` raises two observe-only flags in the progress file's `flags[]` (`attention_raised` / `attention_cleared` events; they clear on their own): `progress_stalled` (no pct increase for longer than the stage's calibrated p90 active time, at least 10 min, pauses excluded) and `burn_ahead` (cost fraction >= 0.5 and >= 2x the progress fraction). They show in `mother status`, `mother list` (`⚠stalled` / `⚠burn`, `(acked)` when acked) and JSON, and enter the needs-attention list only with `MOTHER_PROGRESS_FLAGS_ATTENTION=1` (default `0`). `mother retro` gains `stage_calibration`, `progress_accuracy` (coverage and width ratio at the ≈50% moment, PASS/FAIL vs 70% and `MOTHER_I13_WIDTH_TARGET`, default `1.0`) and `progress_flags` (share of real flags, target >= 50%).

- **Lens wave merge with attribution, dedup, conflicts, coverage gaps and mechanical claim checks (HC-13).** `mother merge-findings [ID] --wave WAVE_ID [--cycle N]` merges `$MOTHER_ROOT/crew/<wave>/wave/c<N>/*.json` through the new `lib/findings_merge.py`, writes `merged.json` (`findings`, `actionable`, `refuted`, `coverage_gaps`, `claims`) and a counts-only `summary.json`, emits a counts-only `claims_verified {verified, refuted, unverified}` event, and prints the worker-facing `actionable` list. Findings at the same path, within 3 lines, with the same target merge into one tagged with every lens (highest severity, `merged_from` keeps the source ids); same location with a different target marks both `conflict: true` with `conflicts_with` (an approximation, since lenses cannot see each other). Every changed file no lens `examined` becomes an advisory `coverage_gap` finding. Cited claims are checked with `git show <head>:<path>` at zero token cost: `verified` = quote found within ±15 lines of the cited line (shown as "citation found", never as correct), `refuted` = file or quote absent (kept in `refuted`, never in `actionable`), `unverified` = quote only elsewhere, or `asserts_existing_code` with no claims (downgraded to advisory in `actionable`). `MOTHER_CLAIM_VERIFY_ENABLED=0` makes every claim `unverified`. `mother status <id>` renders a `=== review findings ===` block from the latest wave. Without `--wave`, `merge-findings` is the unchanged pipeline merge.
- **`mother retro` gate tables (HC-07).** Four new tables: `gates` (per repo and gate: runs/passed/failed/unavailable/skipped, median and p90 duration; median total gate time vs `budget_minutes`; fix-loop health: jobs with a gate failure, fixed within budget, exhausted, overridden, and the median G5 ratio of `gate_fix` run cost to the job's first worker run; zeros until HC-08 emits those events/rows), `gates_ci_agreement` (gate verdict vs CI conclusion on the same head sha via `gh api .../check-runs`; incomplete and pending CI are reported separately and excluded; `enforce-ready` only at n >= 20, agreement >= 90% and median gate time within budget), `red_at_presentation` (per repo per ISO week: PRs with any red check, and red on a check named like a gate; the sha is the head at `pr_marked_ready` when present; `--backfill` evaluates PRs that have no gate data via `gh`, and overrides are counted separately) and `interruptions` (`awaiting_input` with `paused_reason` user/`gate_hold`/`review_hold`/`adherence_blocked`/`operator_hold`, per job, overall and per repo). Completed CI results are cached by sha in `metrics/ci-cache.jsonl`, so a rerun makes no `gh` calls for them. An unavailable/incomplete gate is never counted as passed. `tests/gh_mock.bash` gains `check-runs` and `pr checks` fixtures.
- **Reviewer lenses and `mother review-lens` (HC-12).** `.mother/crew.yml` gains a validated `lenses:` section (`mode`, `default`, `mandatory`, `scopes`, `budget_usd` 0-20 default 3, `cycle_cap` 1-3 default 2) over the lenses `correctness`, `phi-security`, `tests`, `ops-infra`. In PHI repos (`MOTHER_PHI_REPOS`) `phi-security` is injected as default and mandatory and its scope is dropped. `crew_config.select(crew, plan_lenses, changed_files, posture)` (CLI: `crew_config.py select`) returns `[{reviewer, lens, run, skip_reason}]`; skip reasons are `removed_by_plan`, `path_scope` and `posture` (`conservative`); mandatory lenses always run. A plan's yaml `lenses: {add, remove}` is validated at `mother add` (unknown lens fails; removing a mandatory lens fails naming the lens and repo, even with no `crew.yml` in a PHI repo) and stored as `.crew.lenses.plan`. `mother review-lens <id> --lens <name> [--budget-usd N]` runs one read-only lens review through the new lean `perri-lens` agent (default sonnet/medium, `suggested_config.perri` overrides, `--max-budget-usd` cap), records usage as `review-perri:<lens>`, and writes `{findings, examined, cost_usd, decision}` to `$MOTHER_ROOT/crew/<id>/wave/c<cycle>/<lens>.json` only (no finding text in job JSON or events). New lens checklists in `templates/lens-checklists/`, a `patch` phase input (`git diff base...HEAD`, capped at 120 KB) and a `perri-lens:review` request type. The findings contract gains optional `claims[{path,line,quote}]`, `asserts_existing_code` and a per-lens `examined` block (`findings_extract_examined`); existing reviewer output stays valid. `cmd_review_phase` is unchanged.
- **Acceptance-criteria checklist ("ledger-lite", HC-10).** `mother add` seeds `$MOTHER_ROOT/checklists/<id>.json` from the plan's "Acceptance criteria" section (`- [ ] **HC05-3** text` and `- **G5.** text` formats) and sets `criteria_source: "checklist"`. Workers tick criteria with `mother check <id> --done [--evidence X] [--job ID]` (emits `criterion_checked`, no text); `mother status` shows a `=== checklist ===` section. During `build`, done/total refines the progress figure within that stage only (never past it); a missing, empty or unreadable checklist reports `signals.checklist.status: "unavailable"`. All reads go through `mother_criteria_view` (`lib/criteria.sh`), the seam the Phase 3 ledger will replace.

- **Quality gates: `.mother/crew.yml` and `mother gates run`.** A repo declares shell checks (name, `run`, path scope or always, blocking/advisory, `where: any|sandbox`, `timeout_s`, optional `hint`) in `.mother/crew.yml`, read from the job's base ref (`git show <base_ref>:.mother/crew.yml`), never the worktree. `lib/crew_config.py` validates and resolves it; `lib/gates.sh` (`mother_gates_run`) runs the checks and prints one JSON object (status `passed|failed|incomplete`, per-gate results, `not_run`) with no output text, writing full logs and ≤ 4 KB excerpts to side files. Built-in `clean_tree` and `pushed` pre-checks; sandbox gates run `rwx sandbox reset` → `exec -- bash -c` → `stop` and report `unavailable` (never `passed`) when rwx is missing, disabled, errors, times out or HEAD isn't pushed. New: `mother gates run [--job] [--repo] [--base] [--format text|json]`, `mother gates check [--repo] [--ref]`, and a real `mother doctor` subcommand (runs `scripts/doctor.sh`, then a `crew config:` section). `mother add` rejects an invalid `crew.yml` and snapshots a valid one into the job's `.crew` (plan `gates: {max_attempts: N}` overrides); nothing reads `.crew` yet (HC-06 wires it in). Kill switch `MOTHER_GATES_ENABLED=0`; `MOTHER_PHI_REPOS` forces `phi_sensitive`. `mother_watchdog_run` in `lib/proc.sh` is now the single watchdog shared by `mother_rwx_sandbox` and the gate runner; `_rwx_run_action` gains `exec`. Workers are told to run `mother gates run` before claiming done.

- **State safety: three layers so no single mistake destroys the live tree (`~/.mother`).**
  - **Live marker + delete guard.** The runner and every `mother` command ensure `$MOTHER_ROOT/.mother-live`
    exists (never in tests: `MOTHER_TEST_ROOT=1`). New `lib/safe-rm.sh` `safe_rm_tree <path>` refuses `""`, `/`,
    `$HOME` (and its ancestors) and any directory that is or contains a marker. All recursive deletes in
    `bin/` and `lib/` (gc, teardown residue and job-tmp removal, the runner's stale-lock cleanup) and
    `teardown_mother_env` go through it.
  - **Workers no longer carry the real path as `MOTHER_ROOT`.** The worker wrapper exports `MOTHER_LIVE_ROOT`
    instead; every entry point (CLI, runner, run-job, broker, hooks, statusline, libs) resolves
    `${MOTHER_ROOT:-${MOTHER_LIVE_ROOT:-$HOME/.mother}}`, so in-worker `mother await` still finds the tree.
    `setup_mother_env` unsets `MOTHER_LIVE_ROOT`, so test code can never resolve the live tree.
  - **Rotating backups + restore.** The runner takes a `mother-state-<UTC>.tar.gz` at most every
    `MOTHER_BACKUP_INTERVAL` (900s) into `MOTHER_BACKUP_DIR` (outside the tree), atomically and under a
    watchdog. Contents: `jobs events archive drafts cursors metrics attention.json rate-limits.json config.env`
    (`logs/` only with `MOTHER_BACKUP_LOGS=1`). Retention: everything from the last 24h, then one per UTC day for
    30 days. New `mother backup now|list|restore <file> [--yes]`; restore refuses while the runner is running and
    moves the current state to `$MOTHER_ROOT/.pre-restore-<ts>/` instead of deleting it.
  - Docs: `docs/design.md` "State safety"; worker preamble and `CLAUDE.md` now forbid `pkill`/`killall` by
    pattern and tests that touch the real `~/.mother`.
- **Quality gates: `.mother/crew.yml` and `mother gates run`.** A repo declares shell checks (name, `run`, path scope or always, blocking/advisory, `where: any|sandbox`, `timeout_s`, optional `hint`) in `.mother/crew.yml`, read from the job's base ref (`git show <base_ref>:.mother/crew.yml`), never the worktree. `lib/crew_config.py` validates and resolves it; `lib/gates.sh` (`mother_gates_run`) runs the checks and prints one JSON object (status `passed|failed|incomplete`, per-gate results, `not_run`) with no output text, writing full logs and ≤ 4 KB excerpts to side files. Built-in `clean_tree` and `pushed` pre-checks; sandbox gates run `rwx sandbox reset` → `exec -- bash -c` → `stop` and report `unavailable` (never `passed`) when rwx is missing, disabled, errors, times out or HEAD isn't pushed. New: `mother gates run [--job] [--repo] [--base] [--format text|json]`, `mother gates check [--repo] [--ref]`, and a real `mother doctor` subcommand (runs `scripts/doctor.sh`, then a `crew config:` section). `mother add` rejects an invalid `crew.yml` and snapshots a valid one into the job's `.crew` (plan `gates: {max_attempts: N}` overrides); `.crew` drives the in-lifecycle gates (see HC-06 below). Kill switch `MOTHER_GATES_ENABLED=0`; `MOTHER_PHI_REPOS` forces `phi_sensitive`. `mother_watchdog_run` in `lib/proc.sh` is now the single watchdog shared by `mother_rwx_sandbox` and the gate runner; `_rwx_run_action` gains `exec`. Workers are told to run `mother gates run` before claiming done.
- **Quality gates run in observe mode (HC-06).** Every worker run that is heading for success in a repo with a `.crew` snapshot now runs the gates on its head commit (`_run_gates_observe` in `mother-run-job`, after `_finalize_pr_url`, before the sandbox stop and main-dir restore; `no_pr` jobs gate the branch head, unpushed allowed). The job sets `activity=gating` meanwhile (`mother list` shows `[gating]`), emits `gates_started`, one `gate_result` per gate and `gates_completed`, and records `.gates` (`mode`, `effective_mode`, `posture`, `status`, `attempt`/`max_attempts`, `head_sha`, per-gate result/duration/exit code, `not_run`; no output text). Observe never changes state, failure reason, PR or prompt; `mode: enforce` runs as observe (`effective_mode: observe`) until HC-08. `mother status <id>` gains a `=== gates ===` section with failing-gate excerpts from the side files, a `gates incomplete: …` line and budget vs actual. A job without `.crew`, or with `MOTHER_GATES_ENABLED=0`, is unchanged. Tests: `tests/gates_lifecycle.bats`.

- **Typed attention reasons, `mother ack`, and no duplicate pushes while Nostromo is connected.** New needs-attention kind `job_attention` for the closed reasons `progress_stalled`, `burn_ahead`, `gates_incomplete`, `decision_awaiting` (union of job `.attention[]` and progress `.flags[]`), exposed as `attention_reasons` on `mother list/status --format json` and broker snapshot/`query.list`/`query.get`. `mother ack <id> <reason>` and broker `ack {job, reason}` (in `hello`) acknowledge a reason; acks live in `$MOTHER_ROOT/acks/<id>.json`, lapse when the condition's `since` changes, and acked items don't count toward `⚑N`. The broker publishes `runner/broker-clients.json`; `_notify_awaiting` skips the macOS push (recorded as `transport: "suppressed_client"`) while a fresh registry shows a live `await` subscriber. `MOTHER_NOTIFY_SUPPRESS_WHEN_CLIENT=0` restores always-push. Plumbing only: no producers yet.
- **Headless-crew client contract.** `docs/design.md` gains "Headless crew contract (Phase 1)": the additive-only rules, new `activity` values, job keys, `.progress` overlay, attention reasons, event kinds, `progress` broker category, `ack` command and `answer.option` capability. Provisional NDJSON fixtures live in `plugins/mother/tests/fixtures/contract/` and `plugins/mother/scripts/contract-check.sh` validates broker streams against the contract. Docs, fixtures and checker only; no runtime change.
- **Structured operator decisions (HC-02).** A held job can carry a `decision` (`{id, kind, options[{id,label,consequence,takes_text}], opened_at, resolved_at, resolution}`; helpers in `lib/decision.sh`). `mother resume <id> --option <id>` and broker `answer {job, option, source}` answer by option id; plain text still means `resume_with_guidance`, so old clients keep working. New flags `--option`, `--source`, `--session`, `--agent`; every answer records `last_answer` and `decision.resolution`, emits `decision_resolved`, and `resumed` gains `option`/`source`. An unoffered option, a resolved decision, or `--option` on a decision-less job fails with `invalid_state` and changes nothing. `escalate`/`override_open` are refused (`not supported for this hold`) until a hold kind registers a handler. Mother never picks an option itself. Broker `hello` advertises `answer.option`.
- **Workers cannot answer holds.** `mother resume` refuses (exit 1, `refused`) when `MOTHER_JOB_ID` is set, and broker `answer` returns `unauthorized` when the peer process (darwin `LOCAL_PEERPID`) has a `mother-run-job` ancestor; unreadable peer = fail-open, since the CLI guard still applies. Interactive agent sessions (Claudia, terminal agents, Nostromo) are unaffected. `cancel`, `retry` and `force-start` are not guarded.

- **Progress indicator core (HC-09).** Every running job gets an approximate figure, `≈60% · gates 2/3 · ETA ~25m`, in `mother list` (appended to the STATE cell of running/awaiting jobs), a `=== progress ===` section in `mother status <id>`, `.progress` in `mother list/status --format json`, and `.progress` in broker snapshot/`query.list`/`query.get`. It is built from the stage reached (weighted by the stage's historical share of active time), gate results, elapsed active time and cost against the cap/plan estimate; the checklist signal is reported `unavailable` until HC-10. It reaches 100% only on a terminal state, may move backwards (status says why: `moved_back`), and freezes while a job is `awaiting`. New `mother-usage calibrate` (fits per-repo at n ≥ 20, else fleet, to `runner/progress-calibration.json`) and `mother-usage progress-tick` (writes `progress/<id>.json`, never job JSON), driven by `mother-runner`'s `_maybe_progress_tick` (`MOTHER_PROGRESS_INTERVAL`, default 30s; calibration hourly). New broker category `progress` (`progress_updated`, at most one per job per 60s and only on a visible change; `progress_half`). `MOTHER_PROGRESS_ENABLED=0` turns it all off.

### Changed

- `mother-run-job`: the worker spawn-and-poll block is now `_spawn_and_wait <fresh|resume> [prompt_file]`
  (defined before the `SOURCE_ONLY` guard), so a supervisor run can spawn a worker more than once. The
  main path makes one `_spawn_and_wait fresh` call and behaves as before: same `claude` argv, prompt,
  events and job writes. `current_run` and the `worker_spawned` event gain an additive `mode` key.
- `_spawn_and_wait resume <prompt_file>` re-enters the job's `.session_id` with `claude -p --resume`
  (prompt file on stdin; no plan/preamble build, no `pending_answer` consumption) and runs the same poll
  loop. It is groundwork for quality-gate fix turns: nothing calls it yet, and continuation, operator
  resume and adherence rework still start fresh sessions.
- Each call uses its own marker/wrapper files (the first keeps `<id>.exit` / `<id>.wrap`, later calls get a
  `.<n>` suffix) and its own `log_offset_at_spawn`. New `_record_run_usage_for_last_spawn <outcome> <run_kind>`
  writes a separate `runs.jsonl` row for the last spawn; `_append_metrics` is now a wrapper for it.

## [0.3.8] - 2026-10-16

### Added

- **`mother gc` reclaims idle Rust `target/` dirs in job worktrees.** A Cargo job worktree's `target/`
  (9-14 GB each) is deleted once every job on the worktree is `succeeded`/`failed`/`cancelled`, none is
  adherence-pending or in pipeline review, and nothing anywhere in it changed for `MOTHER_CARGO_TARGET_IDLE_MINUTES`
  (default 10). Fail-closed: only a real `target/` dir holding `CACHEDIR.TAG` next to a `Cargo.toml` in a
  linked worktree (`.git` is a file), never a symlink, a main checkout or a main-dir job. A queued/dispatched
  job that has no `work_dir` yet protects the worktree its branch will use (the whole repo if that can't be
  derived); the in-use check is repeated right before the `rm`. The job list is read once per pass.
  Settings: `MOTHER_CARGO_TARGET_PURGE` (`0`/`false`/`no`/`off` or an unrecognised value = report only),
  `MOTHER_CARGO_TARGET_IDLE_MINUTES`, `MOTHER_CARGO_TARGET_PURGE_EXCLUDE`. It runs in the hourly sweep and
  when the low-disk gate trips. Deliberately not a shared `CARGO_TARGET_DIR`: cargo's freshness check can
  silently reuse another checkout's binaries.
- `mother status` shows a `Rust build dirs:` line (and `rust_build_dirs` in `--format json`); the low-disk
  needs-attention reason and runner log include Rust build-dir size when `mother gc` has measured it
  (`$RUNNER_DIR/cargo-targets.json`).

### Changed

- The report-only main-checkout `target/` scan no longer mislabels job worktrees as "main checkout".

## [0.3.7] - 2026-10-09

### Changed

- Documented `mother archive <id>` (single-job archive) in `mother --help`, the Mother skill and the README;
  clarified that the bulk form sweeps all sessions' jobs.
- `mother archive --older-than` now rejects a non-integer value with a one-line error instead of a bash
  arithmetic error.

## [0.3.6] - 2026-10-08

### Added

- **`mother preview up --stack <ref|@worktree>`.** Passes the preview-stack source ref through to
  `preview-stack up --stack` (default unchanged: `MOTHER_PREVIEW_STACK_REF`, else `main`), so a job that
  changes preview-stack itself can verify its branch live. Refs are validated (no leading `-`, `..`,
  whitespace or shell metacharacters) and never shell-interpolated. `@worktree` is only accepted for jobs on
  the `preview-stack` repo and resolves to the job's branch, which must be pushed (same "push first" check).

## [0.3.5] - 2026-10-08

### Added

- **Clickable notifications.** The `terminal-notifier` transport now sends `-group mother-<id>`
  and a click action: `-open <pr_url>` when the job has a PR, otherwise `-execute` opening
  Terminal on `mother status <id>` (override with `MOTHER_NOTIFY_CLICK_COMMAND`, run as
  `<cmd> <id>`). Bodies stay argv-only. `mother_notify` takes an optional 4th `pr_url` arg.
- `mother doctor` warns on macOS when `terminal-notifier` is missing (clicks open Script Editor).

## [0.3.4] - 2026-10-08

### Fixed

- **`mother force-start` is now a quota override only.** It no longer bypasses `--depends-on`
  gates: a forced queued job with unmet dependencies stays `queued` ("quota override set; still
  waiting on <dep ids>") and dispatches once they merge, even over the quota cap.
  The old release-past-the-gate behaviour is now the explicit `mother force-start <id> --ignore-deps`
  (prints which gates it bypasses; sets `force_ignore_deps`, emits `dependency_gate_bypassed`).
  The `force_ignore_deps` field is additive; it is cleared wherever `force_start` is.

## [0.3.3] - 2026-10-07

### Fixed

- **Adherence review no longer loops on a succeeded job** (one job got 1532 Opus reviews in
  ~15.7h). Root cause: the verdict notes were interpolated into a jq filter string, so notes
  containing a backslash (e.g. `App\Support\...`) made the state write fail silently; the job
  stayed `adherence_pending` and was re-reviewed every tick, starving other jobs' reviews. Notes
  are now passed with `jq --arg`.
- Loop guard: reviews are keyed on the PR head SHA (`adherence_reviewed_sha`,
  `adherence_sha_runs`). A passed head is never re-reviewed, and any head gets at most
  `MOTHER_ADHERENCE_MAX_RUNS_PER_SHA` (default 3) spawns, which covers verdict-less or erroring
  reviews too. At the cap the runner stops, emits `adherence_capped` and sets a
  `needs_attention` (`adherence_loop_capped`) flag instead of looping. `mother retry`,
  `escalate` and `reconcile` reset the counter and clear that flag.

### Added

- `adherence_loop` needs-attention item (statusline `⚑`, `mother status`) and a `mother doctor`
  section for any job with more than `MOTHER_ADHERENCE_LOOP_THRESHOLD` (default 5)
  adherence reviews in the last hour.

## [0.3.2] - 2026-10-06

### Added

- **`mother gc [--dry-run]`**: disk hygiene sweep, also run in the hourly archive
  ride-along. Removes orphaned Xcode DerivedData (workspace path gone), runs
  `go clean -cache` over `MOTHER_GOCACHE_MAX_GB` (default 10) when no job is running (skips
  with a reason if `go` is unusable), removes `$MOTHER_ROOT/tmp/<job-id>` of jobs with no live
  record, and reports (never removes) main-checkout Cargo `target/` dirs over 10 GB.
  `MOTHER_GC_ENABLED=0` disables the scheduled runs.
- **Low-disk dispatch guard**: below `MOTHER_MIN_FREE_GB` (default 20, `0` disables, also in
  `config.env`) free on the next job's volume, the runner stops dispatching (running jobs are
  never touched), shows a `low_disk` needs-attention item and triggers one `mother gc`
  (at most every `MOTHER_LOWDISK_GC_INTERVAL`, 600s). Dispatch resumes on its own.
- Each worker runs with a job-scoped `TMPDIR` (`$MOTHER_ROOT/tmp/<job-id>`), removed at teardown.
- `teardown_residue` event and needs-attention item for a worktree directory that could not be
  fully removed, with a suggested manual command (never sudo).

### Changed

- **Teardown no longer waits on Docker.** With Docker unreachable the worktree is still
  removed (unsafe-worktree and race checks unchanged) and the job is parked as
  `docker_unreachable_worktree_done` (`docker_pending: true`); later drains retry only the Docker
  part, silently, and emit `teardown_completed` when it finishes. Previously ~4,300 deferrals
  left every worktree in place while Docker was down.
- Leftover non-git residue directories are removed after worktree removal instead of failing the
  teardown with `worktree_error`.

## [0.3.1] - 2026-10-05

### Changed

- `lib/preview.sh` no longer re-implements the kill-tree helper or the event/job-file
  writers: `mother_kill_tree` now lives in `lib/proc.sh` (shared with `lib/rwx.sh`), and
  `_preview_event` / `_preview_job_update` delegate to the state.sh primitives
  (`mother_event_append` / `mother_job_update`, the latter now accepting extra jq args). No behaviour change.
- Trimmed the `mother-run-job` header comment (prompts are on stdin).

### Added

- Test that the plugin, marketplace and changelog versions agree.

## [0.3.0] - 2026-10-04

### Added

- **`mother preview`: per-job preview stacks with guaranteed teardown.** A worker can
  launch an RWX preview stack (`Carefeed/preview-stack`: admin-portal, family-portal,
  payments, referral-monitor) of its own *pushed* branch to check a behavioural
  acceptance criterion: `mother preview up|wait|info|verify|call|fake|down`. One stack per
  job (`job-<id slug>`), components picked per job, owner secrets kept in a `0600` file and
  only ever passed to `curl` on stdin. Exit codes 0 ok / 1 failure / 2 usage / 3 refused /
  4 still starting.
- **Teardown on every path** (`lib/preview.sh`): `mother-run-job` stops the stack after every
  worker exit (`_preview_post_exit`, also from the EXIT trap, with the newer-worker guard) and
  before a fresh attempt (`_preview_pre_spawn`); `mother-runner`'s orphan reaper stops a
  SIGKILLed supervisor's stack for every isolation (`_orphan_preview_stop`). Best-effort,
  event-only (`preview_up`, `preview_ready`, `preview_stop`).
- Config: `MOTHER_PREVIEW_ENABLED`, `MOTHER_PREVIEW_BACKEND`, `MOTHER_PREVIEW_STACK_BIN`,
  `MOTHER_PREVIEW_STACK_REF`, `MOTHER_PREVIEW_WAIT_TIMEOUT`, `MOTHER_PREVIEW_STOP_TIMEOUT`,
  `MOTHER_PREVIEW_CURL`, `MOTHER_PREVIEW_POLL_INTERVAL`.
- Preamble "Preview stacks" section and a Cody bullet.
- **Backend seam; operations deferred.** Only the `preview-stack` CLI backend exists. The
  operations control-plane backend plugs into `_preview_backend_up` / `_preview_backend_stop`
  later without touching the commands or hooks.

## [0.2.1] - 2026-10-04

Version bump so `claude plugin update` refreshes caches that already hold 0.2.0. It picks up
prompts-on-stdin (#43, listed under 0.2.0 Security below) and everything else merged since.

## [0.2.0] - unreleased

Operator-facing signals made trustworthy.

### Security

- **Prompts go to `claude` on stdin, never argv.** Workers (`mother-run-job`),
  `review-phase` and `adherence-review` previously passed the whole plan/diff
  as `-p "<text>"`, exposing it to `ps`, EDR command-line scanners (a diff
  containing a curl probe tripped a ThreatDown alert) and `E2BIG`. They now
  run `claude -p --output-format stream-json --verbose` with the prompt on
  stdin. The plugin cache must be refreshed for the fix to take effect.

### Added

- **Needs-attention list** (`lib/attention.sh`): `mother status` with no id now
  prints a queue overview, awaiting jobs and a needs-attention section
  (`--format json` supported); `mother list` prints a `⚑ N item(s) need
  attention` footer; the statusline cache gains a 6th `ATTENTION` field
  rendered `⚑N`. The daemon refreshes `attention.json` every
  `MOTHER_ATTENTION_INTERVAL` seconds. Sources: stalled teardowns, PRs open
  more than `MOTHER_TEARDOWN_PR_OPEN_ATTENTION_DAYS`, blocked dependencies,
  unrestored `mother:auto-stash:*` stashes, jobs carrying a `needs_attention`
  field, and a stale plugin cache. Never calls `gh`.
- **Awaiting push notifications** (`lib/notify.sh`, `_notify_awaiting`): one push
  when a job enters `awaiting`, a reminder at 24h then daily, coalesced when
  many are due; transports `terminal-notifier` / `osascript` (argv-safe) /
  `command` / `none`. Never auto-acts on an awaiting job.
- `--depends-on` waits for the dependency's **PR to merge** (or a `no_pr`
  dependency); `dep_wait` job field, `dependency_waiting` / `dependency_blocked`
  / `dependency_satisfied` events. Blocked dependents are never auto-cancelled.
- **Durable daemon config** (`lib/config.sh`): `mother-runner` reads
  `$MOTHER_ROOT/config.env` (`MOTHER_*=value` lines, parsed not sourced, env
  vars win) before applying defaults, so `MOTHER_CONCURRENCY` survives
  `mother daemon install` re-rendering the launchd plist. The installer moves an
  existing plist's `MOTHER_CONCURRENCY` into `config.env` first (never lowering
  it). `mother status` (and `scripts/doctor.sh`) print the effective
  concurrency and its source (`env` / `config file` / `default`), published by
  the runner to `runner/effective-config.json`.
- **RWX sandbox lifecycle** (`lib/rwx.sh`): for repos that commit
  `.rwx/sandbox.yml`, `mother-run-job` resets the job's RWX sandbox before the
  first spawn of each fresh attempt (attempt key `escalation_count:retry_count`;
  resume/continuation/rework/later pipeline phases keep it) and stops it after
  every worker exit, before the main-dir stash restore and lock release.
  Best-effort and time-bounded (`MOTHER_RWX_RESET_TIMEOUT` / `MOTHER_RWX_STOP_TIMEOUT`,
  kill switch `MOTHER_RWX_SANDBOX_ENABLED=0`); recorded as `rwx_sandbox_reset` /
  `rwx_sandbox_stop` events and the audit-only `rwx_sandbox` job field, never
  affecting job outcome. The job preamble gains an "RWX sandboxes" section.
- `mother-runner` publishes its CLI path to `runner/cli-path`; the hook prefers it.
- `scripts/doctor.sh` warns when the plugin cache differs from the checkout.

### Fixed

- **Scraped PR URLs are verified before they are recorded.** The live poll-loop
  capture and the finalization fallback used to take any same-repo
  `github.com/<owner>/<repo>/pull/N` URL out of the worker transcript — so a doc
  the worker merely *read* (e.g. a Read `tool_result` linking an already-merged
  PR from another branch) became the job's `pr_url` and emitted `pr_opened`
  seconds after `started`. Both paths now go through `_accept_scraped_pr_url`,
  which accepts a URL only when the PR's head branch is the job's branch
  (`expect_branch_mismatch` jobs accept any head) or the PR contains one of the
  job's own commits, and always rejects a MERGED/CLOSED PR while the job has no
  commits beyond `base_ref`. A rejection records nothing and emits
  `pr_url_rejected {url, reason}` once per URL per spawn. Definitive reasons
  (`head_branch_mismatch`, `merged_before_job_commits`,
  `closed_before_job_commits`) are remembered — the live loop doesn't re-query
  `gh`. Transient reasons (`pr_unresolved`, `evidence_indeterminate`,
  `gh_unavailable`) carry `transient: true`, are not remembered, and are retried
  on the next poll tick, up to 10 failures per URL per spawn
  (`MOTHER_PR_TRANSIENT_RETRY_CAP`), after which finalization decides. With `gh` missing the
  live path records nothing; finalization keeps its offline behavior and emits
  `pr_url_unverified`. All candidate URLs are now tried newest-first, so a
  valid PR isn't shadowed by an unrelated URL read later.
- Teardown: healthy `pr_open`/`pr_open_live` waits no longer increment
  `deferrals` or write a `teardown_deferred` event every sweep.
- Teardown: a job that never created a worktree (empty `work_dir`, no worktree
  registered for its branch) clears on the next sweep instead of parking as
  `worktree_probe_failed` forever; a real probe failure is flagged after 2
  stalled passes (`MOTHER_TEARDOWN_PROBE_FAILED_MAX_DEFERRALS`).
- The `UserPromptSubmit` hook no longer replays months-old archived job events
  as live failures: it reads from the daemon's CLI rather than a possibly stale
  plugin cache, and applies its own `MOTHER_EVENTS_MAX_AGE_HOURS` age floor.

### Changed

- Plugin version `0.1.0` → `0.2.0` (so `claude plugin update` refreshes the cache).

## [0.1.0] - unreleased

Initial scaffolding for the Mother plugin.

### Added

- `mother` CLI: add / list / status / logs / peek / cancel / retry / events / drafts / archive / run.
- `mother daemon` subcommand: start / stop / status / install / uninstall (macOS launchd; Linux systemd TBD).
- `mother` skill for natural dispatch from inside an interactive Claude Code session.
- Reference `archie` (planner) and `cody` (worker) agent definitions.
- `UserPromptSubmit` hook that surfaces queue events in the next Claude reply.
- `mother-switcher` fzf-based tmux popup for job browsing, log-tail, cancel, retry.
- Opt-in statusline segment (`statusline/segment.sh`) with ANSI colour counts.
- `scripts/install.sh` and `scripts/doctor.sh` bootstrap + dependency checks.
- Design doc at `docs/design.md`.

## [Unreleased] - truthful terminal states

### Fixed

- Failures are routed by reason instead of always escalating the model tier.
  `no_pr_no_push` (reconcile, else hold), `rework_no_new_commit`,
  `branch_create_failed` and `checkout_failed` (hold) never escalate;
  `worktree_create_failed`, `runner_died_early` and `unspecified` get one
  as-is retry then a hold; everything else keeps reconcile-then-escalate.
  A hold is `awaiting` / `activity: operator_hold` with a question naming the
  next commands (`resume`, `retry`, `reconcile`, `cancel` all accept it).
  Every `failed` transition now persists `.failure_reason` on the job.
  Kill switch: `MOTHER_FAILURE_ROUTING_ENABLED=0`.
- A rework/resume run that started with an open PR or pushed branch can no
  longer report `succeeded` without pushing anything new; it fails
  `rework_no_new_commit`. Kill switch: `MOTHER_REWORK_ADVANCE_CHECK_ENABLED=0`.
- A main-dir job that fails during workspace setup (`branch_create_failed`,
  `checkout_failed`), or whose supervisor dies, now restores the operator's
  auto-stashed tracked and untracked changes — before releasing the workspace
  lock — instead of leaving them only in `git stash list`.

## [Unreleased] - cost visibility, `--max-cost` enforcement, `--effort` passthrough, `mother retro`

### Added

- `bin/mother-usage`: a new Python 3 (stdlib-only) transcript parser and cost
  engine. Subcommands: `parse` (per-run token/cost/actor accounting from a
  worker's stream-json log), `classify-exit` (structured failure reasons from
  exit code + log tail), `publish-rates` (publishes `lib/rates.json` to
  `~/.claude/model-rates.json` for Bishop to read, never downgrading),
  `retro` (the 11-table cost/outcome/failure report).
- `lib/rates.json`: static per-model pricing table, using published per-MTok
  list prices with the cache_write_1h multiplier calibrated against real
  archived job logs (see "Known limitation" below for the separate,
  unresolved output-token undercount this pricing sits on top of).
- `lib/usage.sh`: bash glue — `mother_claude_extra_args` (builds `--effort`
  and MCP-scoping flags for every `claude` invocation), `mother_record_run_usage`
  / `mother_recompute_job_cost` (one schema-2 `runs.jsonl` row per worker run;
  `actual_cost_usd` is now the true cumulative sum across every run for a
  job — never reset by retry/escalate/continuation/adherence rework),
  `mother_usage_check_live` (live cost/token polling), `mother_classify_exit`.
- `--effort` now actually reaches the `claude` CLI at all three direct call
  sites (worker spawn, `mother review-phase`, `mother adherence-review` via
  `MOTHER_ADHERENCE_EFFORT`) — previously resolved internally but never
  passed through.
- `mother add --max-cost USD` is now enforced. A job that exceeds its cap
  pauses to `awaiting` (`paused_reason: cost_cap`) via a `PreToolUse` hook
  (`hooks/mother-cost-gate.sh`) that blocks all tool calls except
  `mother await`, with a post-grace forced-pause fallback. Resuming a
  cost-capped job requires `mother resume <id> --max-cost <usd>|none`.
- `mother list` gains a COST column (actual / `~live` / spend-over-cap).
- `mother retro --since <window> [--format table|json] [--backfill]`: an
  11-table retrospective (outcomes, failure reasons, escalation, adherence,
  awaiting, tokens & cost, turns & context, wall-clock, repos served,
  teardown backlog, Perri decision mix) built from job records, events, and
  `runs.jsonl`/`usage-backfill.jsonl` — never mutates `runs.jsonl` itself.
- Structured failure reasons: every `failed` event now carries a `.reason`;
  the non-zero-exit path classifies via `mother-usage classify-exit`, and a
  guard in `_transition`/`_job_transition` injects `reason: unspecified` (plus
  a `failure_reason_missing` event) for any caller that omits one.
- Statusline: a fifth cache field renders a magenta `$!N` token-alert count
  (jobs whose cumulative tokens crossed `MOTHER_TOKEN_ALERT_THRESHOLD` in the
  last 24h). Backward compatible with older 3/4-field caches.
- Headless workers, `review-phase`, and `adherence-review` invocations now
  scope MCP servers to `templates/worker-mcp.json` (empty by default) via
  `--strict-mcp-config --mcp-config`, dropping the operator's personal MCP
  connectors from every background job. No `ENABLE_CLAUDEAI_MCP_SERVERS` env
  var was needed — the flags alone zero out `claude.ai` connectors. Measured
  with two real `claude -p "Reply with exactly: OK" --model sonnet --effort
  low` calls in a scratch repo (`--agent mother:cody`, same agent every
  worker uses):

  | | tools | MCP servers | turn-1 fixed prefix (input+cache_read+cache_create) |
  |---|---|---|---|
  | before | 262 | 32 | 48,809 tokens |
  | after (`--strict-mcp-config --mcp-config templates/worker-mcp.json`) | 27 | 0 | 39,394 tokens |

  That's a ~19% cut in the fixed prefix — real, but well short of "cutting
  the prefix substantially" (this entry's own earlier wording, corrected
  here): most of the baseline prefix turns out to be Claude Code's own
  built-in tool/system-prompt overhead, not the ~30 personal MCP connectors'
  schemas. Core tools (Bash, Read, Edit, Write, Task/Agent, …) are unaffected
  and `--agent mother:cody` still resolves normally. Kill switch:
  `MOTHER_WORKER_MCP_SCOPE=0`.

### Changed

- `runs.jsonl` schema bumped to `schema: 2`. **`tokens_in`/`tokens_out` on
  each row now cover only that run's log slice**, not the whole job's
  cumulative log — the previous behavior double-counted resumed/escalated/
  continued jobs across every prior run. Bishop's per-agent token totals
  will read lower for multi-run jobs after this change; this is the fix, not
  a regression. `actual_cost_usd` is the sum of a job's `runs.jsonl` rows and
  is always a number (0, never null) once a job reaches a terminal state.

### Known limitation — output-token accounting undercounts true spend

Per-turn stream-json `usage.output_tokens` reliably matches the CLI's own
final `input`/`cache_read`/`cache_creation` totals (see one archived example:
per-turn summed `input=482` vs the result event's `inputTokens=482`,
`cache_read_input_tokens=41,973,002` vs `41,973,002`+cache_creation match to
within noise) — but it undercounts true OUTPUT tokens by roughly an order of
magnitude on the same run (`output_tokens` summed per-turn: 4,798; the same
run's `result.modelUsage.outputTokens`: 94,168), almost certainly because
extended-thinking tokens are billed as output but are not reflected in each
per-turn delta the way visible-text output is. Spot-checked against 13
real archived logs (sonnet-only, opus-only, and mixed):

| log | models | `cost_usd` (per-turn, what Mother now records) | `cli_cost_usd` (CLI's own `result.modelUsage` total) | gap |
|---|---|---|---|---|
| `20260801T211708Z-47db9949` | opus | $28.07 | $34.61 | 18.9% |
| `20260801T140932Z-71946e79` | opus+sonnet | $30.34 | $40.94 | 25.9% |
| `20260803T181938Z-cb4913dc` | opus | $16.07 | $19.84 | 19.0% |
| `20260801T005248Z-ecc46354` | opus+sonnet | $7.11 | $11.39 | 37.6% |
| `20260803T150909Z-967d5faa` | opus+sonnet | $19.09 | $27.32 | 30.1% |
| `20260802T142924Z-d90b0f42` | sonnet | $9.13 | $15.73 | 42.0% |
| `20260805T150404Z-128fb190` | sonnet | $1.30 | $2.49 | 47.8% |
| `20260803T000922Z-0d0e65ec` | sonnet | $6.29 | $11.83 | 46.9% |
| `20260803T123059Z-d262a72d` | sonnet | $1.96 | $3.95 | 50.4% |
| `20260803T171153Z-c8b925b1` | sonnet | $2.42 | $4.93 | 50.9% |
| `20260802T200134Z-7ce50e93` | sonnet | $1.03 | $2.02 | 48.8% |
| `20260802T200259Z-3e9eb153` | sonnet | $2.00 | $4.39 | 54.5% |

This means `actual_cost_usd`/`live_cost_usd`/`mother retro`'s cost tables are
a real, structural **undercount** of true spend (roughly 20–55% low,
apparently worse on sonnet-heavy runs than opus-heavy ones — small sample,
not yet enough logs to say why). **No rate-table adjustment can fix this**
— the gap is in the *token counts* recorded per-turn, not in the per-token
price. The plan's Phase B1 calibration requirement (rate-table cost within 2%
of `costUSD`) is consequently NOT met, and can't be met without either (a)
recovering the missing output tokens some other way (the previous, reverted
correction was one attempt, but it broke the calibration check's validity and
had an unreviewed actor-cost redistribution formula), or (b) accepting the
undercount and treating `cli_cost_usd` purely as an advisory drift signal.
This was raised to the operator via `mother await` rather than deciding
unilaterally a second time. `cli_cost_usd` is exposed on every schema-2 row
specifically so this gap stays visible and auditable in the meantime.
