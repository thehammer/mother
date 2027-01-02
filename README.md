# Mother

> *"Mother, may I?"*

**Mother** is a local background-work orchestrator for [Claude Code](https://docs.anthropic.com/en/docs/claude-code/overview).
You converge on a plan in conversation, Mother runs it in a git worktree while
you keep working, and completion surfaces in your next message.

Named for the ship's computer in *Alien* (`MU/TH/UR 6000`) and the children's
permission game. Both are apt: Mother grants or denies permission, mediates
between you and your agents, and never runs without explicit consent.

## How it works

```
  you ─── converge on a plan ─── Claude
                                   │
                                   ▼
                        spawns archie (planner)
                                   │
                                   ▼
                      plan draft ──── you review
                                   │
                               approved
                                   │
                                   ▼
                      ┌──── MU/TH/UR ────┐
                      │   (daemon)       │
                      │                  │
                      │  worktree        │
                      │     │            │
                      │     └─ cody ─── implements, opens PR
                      └──────────────────┘
                                   │
                  PR opened ─── notification ─── next reply
```

## What ships in this plugin

- `mother` **skill** — Claude's natural handle into the system. Triggers when
  you agree to ship a plan, ask "what's running?", or want to cancel/retry.
- `mother` **CLI** — `add`, `list`, `status`, `peek`, `logs`, `plan`, `attach`,
  `cancel`, `retry`, `await`, `resume`, `events`, `drafts`, `archive`, `run`,
  `daemon install|start|stop|status|uninstall`.
- `mother-runner` **daemon** — long-lived process that picks up queued jobs
  and spawns workers. Managed via launchd on macOS.
- `mother-run-job` **worker spawner** — sets up the worktree, composes the
  worker's prompt (capabilities preamble + resume context if applicable +
  user's plan), spawns `claude --agent "$MOTHER_WORKER_AGENT" -p < <prompt-file>`
  (prompt on stdin, never argv; default agent: your local `cody` if you have one, else the plugin-shipped
  `mother:cody`) as a headless background process, tees the log, polls for
  completion. Verifies the artifact (PR URL or pushed branch) before
  marking succeeded — see _Reliability behaviors_ below.
- `UserPromptSubmit` **hook** — surfaces state changes (succeeded, pr_opened,
  failed, awaiting) in your next user message as a `<system-reminder>`.
- **Pause / resume** — workers can pause themselves mid-job for operator
  input via `mother await --question "..."`; the operator answers with
  `mother resume <id> "<answer>"` and a fresh worker continues from the
  same worktree (commits + uncommitted edits preserved). The daemon also
  auto-pauses jobs when the user's Claude Code quota cap is reached and
  auto-resumes them when the window resets. See _Reliability behaviors_.
- **Capabilities preamble** — `plugins/mother/templates/preamble.md` is
  prepended to every worker's prompt at spawn time, teaching agents how
  to call `mother await` and warning them not to yield mid-work in
  `claude -p` mode. The on-disk plan file stays the user's authored
  content — Mother decorates at spawn, not at queue time. Override with
  `MOTHER_PREAMBLE_PATH=/path/to/custom.md` or disable by pointing at
  `/dev/null`.
- Reference `mother:archie` (planner) and `mother:cody` (worker)
  **agents** — plugin-shipped defaults, namespaced under the plugin. Claude
  Code exposes plugin-shipped agents as `<plugin>:<agent>`, so a fresh
  install gives you `mother:archie` and `mother:cody`. If you already have
  an unprefixed `cody` in `~/.claude/agents/` (or project-level in
  `<repo>/.claude/agents/`), Mother prefers your personal version
  automatically — the shipped one is a fallback for fresh installs.
  Force the shipped version with `MOTHER_WORKER_AGENT=mother:cody` or
  pick an entirely different worker with `MOTHER_WORKER_AGENT=<name>`.
- `mother-switcher` **fzf popup** — bind to your tmux prefix (`prefix Space`);
  live log tail in the top pane, queue across the bottom; cancel/retry/
  archive/plan bindings. Press enter on a row to swap the preview to a
  follow-mode tail of that job's log; esc closes.
- Opt-in **statusline segment** — `source plugins/mother/statusline/segment.sh`
  and call `mother_segment` for a compact render like `Q ▶2 ⏸5 ?1 !1 🚦`
  (running, queued, awaiting, failed, quota-gate-active). Optionally call
  `mother_capture_rate_limits "$input"` from the same script to enable
  the daemon's quota-aware dispatch (see _Quota awareness_).

## Requirements

- macOS (launchd daemon) or Linux (systemd TODO — start manually for now)
- `bash` 4+ (macOS `/bin/bash` is 3.2; `brew install bash` if needed)
- `jq`, `tmux`, `fzf`, `git`, `python3` (for `mother peek`)
- [Claude Code](https://docs.anthropic.com/en/docs/claude-code/overview) (`claude`) on PATH

## Install

```
/plugin marketplace add thehammer/mother
/plugin install mother
```

Then bootstrap the daemon and symlinks:

```
plugins/mother/scripts/install.sh   # symlinks bin/* into ~/.local/bin + runs doctor
mother doctor                        # verify deps, then validate any .mother/crew.yml
mother daemon install                # launchd plist on macOS
mother daemon start
```

Optional:

```
# tmux popup
echo 'bind Space display-popup -w 80% -h 80% -E "$HOME/.local/bin/mother-switcher"' >> ~/.tmux.conf
tmux source-file ~/.tmux.conf

# statusline segment + quota-aware dispatch
source "$PLUGIN_DIR/plugins/mother/statusline/segment.sh"
mother_capture_rate_limits "$input"   # writes ~/.mother/rate-limits.json
# then include "$(mother_segment)" in your statusline renderer.
# `$input` is the JSON Claude Code pipes in via stdin — you'll have already
# captured it (e.g. `input=$(cat)`) before this point.
```

## Usage sketch

```
# 1. propose a plan (archie agent produces one, or write your own)
# 2. review + approve
# 3. queue it
mother add \
  --plan-file /tmp/my-plan.md \
  --repo my-service \
  --branch fix/TICKET-1234-slug \
  --isolation worktree \
  --max-cost 3

# 4. keep working in your Claude session.
#    mother runs the job headless; completion surfaces via the hook.

# 5. peek / logs / manage
mother list
mother peek <id>
mother logs <id> --follow
mother cancel <id>

# 6. if a worker pauses to ask a question (state goes to `awaiting` —
#    surfaced as `?N` in the statusline segment), see the question with
#    `mother peek <id>`, then answer:
mother resume <id> "Use option B (LRU). The traffic pattern is recency-skewed."
# (or pipe a longer answer: `mother resume <id> --from-file answer.md`)
```

Or, from inside tmux: hit your bound key (default `prefix Space`) and use the
switcher.

## Dependencies and replaced jobs

`mother add --depends-on ID[,ID...]` keeps a job `queued` until each dependency has succeeded **and** its work has
reached the branch this job builds on. A PR merged into some other branch does not count until a later PR carries it
there; `mother status <id>` names both branches. A dependency in another repo must reach that repo's default branch.

A job cancelled and added again gets a new id, and its dependents still name the old one. Add the replacement with
`--replaces` to move them in the same step:

```bash
mother add --replaces <old-id> --plan-file plan.md --repo my-service --branch fix/slug
mother replace-dep <old-id> <new-id> --dry-run   # for jobs already added
mother replace-dep <old-id> <new-id>
```

Queued, awaiting, failed and cancelled dependents move; ready, running and succeeded ones are reported and left.
`mother retry` needs no move: it keeps the job id.

## Maintenance mode and upgrades (`mother drain` / `undrain` / `upgrade`)

`mother drain [--reason TEXT]` writes `$MOTHER_ROOT/runner/drain.json` (0600: `since`, `by`, `reason`). While it
exists the runner starts **no** new job: ready, promoted, retried, resumed and `force-start`ed jobs all wait
(`force-start` refuses, saying "draining"). Running jobs, their supervisors and workers, adherence reviews already
in flight, teardown and archive are not affected. The flag survives a runner restart (`mother daemon start` says so);
only `mother undrain` (or the end of a successful `mother upgrade`) clears it.

- `mother drain --wait [--timeout SECS]` blocks until no supervisor is running (default 900s), listing what is still
  running every 30s. Exit 0 idle, exit 3 timeout (drain stays on). It never signals, pauses or kills a job.
- `mother drain --status` and `mother status` (`dispatch: DRAINING since <time> (<reason>), N running, M waiting`) are
  open to anyone. A drain on for more than 60 minutes raises an info-level `drain_stuck` attention item.
- `drain`, `undrain` and `upgrade` are **owner-only**, the same refusal as `mother limiter mode`: refused from a
  worker, an agent session (`CLAUDECODE` / `CLAUDE_CODE_ENTRYPOINT`) or a non-TTY stdin.
- `mother upgrade [--timeout SECS] [--dry-run] [--resume] [--restart-with-running] [--undrain]` runs the safe sequence on the
  checkout the runner runs from (`$MOTHER_CODE_ROOT/mother`; must be on `main`, clean, `git fetch` working): drain,
  wait for idle, `git pull --ff-only`, rebuild the broker if Go/broker files changed, `mother daemon stop` / `start`
  (verifies a new runner pid and that `mother status` answers), undrain, then prints old/new commit and the limiter
  line. A manual drain already on at the start is left ON (`--undrain` removes it). A timeout exits 3 with drain left ON and nothing pulled; it never proceeds with jobs running unless you pass
  `--restart-with-running`. Any failure names the step and leaves drain ON. `--dry-run` prints the steps and changes
  nothing (it skips the fetch).

Safe manual sequence: `mother drain --wait`, `git pull --ff-only`, `mother daemon stop && mother daemon start`,
`mother undrain`.

## Preview stacks (`mother preview`)

A worker that has to check a *behavioural* acceptance criterion (something only a
running app shows) can launch a **preview stack** of its own pushed branch, check
it, and have Mother stop it however the job ends. A preview stack is an RWX app run
from `Carefeed/preview-stack`: admin-portal (`ap`), family-portal (`fp`), payments
and referral-monitor (`rm`) on public `https://stk-<id>-ap--carefeed.rwx.run` URLs
with synthetic data. One stack per job, id `job-<job id slug>`, components picked per
job, **pushed refs only** (never local patches).

```
mother preview up [--components c,c] [--with c,c] [--ap|--fp|--payments|--rm <ref>] [--no-wait] [--json]
mother preview wait [--timeout <s>]        # keep waiting after exit 4
mother preview info [--live]               # record (and the stack's /__stack/info)
mother preview verify                      # preview-stack verify, exit code passed through
mother preview call GET|POST <path> [--token <NAME>] [--data <json>]
mother preview fake <scenario> [--source aidin|curaspan|careport] [--body <json>]
mother preview down
```

Needs `MOTHER_JOB_ID` (workers have it) or `--job <id>`. `up` defaults the components
from the job's repo (`admin-portal` → `ap`, `family-portal` → `ap,fp`, `payments` →
`ap,payments`, `referral-monitor` → `rm`), refuses to launch unless HEAD is pushed, and
waits until the stack's health endpoint reports this launch and the job's own component
runs the expected SHA. Owner secrets (rm stacks) go to a `0600` file under
`$MOTHER_ROOT/runner/` and are only ever handed to `curl` on stdin by
`mother preview call` / `fake`; they never reach job JSON, events, argv or output.

Exit codes: `0` ok, `1` failure, `2` usage/validation, `3` refused (disabled or backend
unavailable), `4` still starting (run `mother preview wait`).

**Teardown is guaranteed in layers:** `mother preview down`; `mother-run-job` stops the
stack after *every* worker exit (success, failure, cancel, awaiting, continuation, crash);
a fresh attempt stops a leftover stack before spawning; `mother-runner`'s orphan sweep stops
a SIGKILLed supervisor's stack; and the stack idles out on its own after 10 minutes.
Stops are best-effort, watchdog-bounded and emit `preview_stop` events only — they never
change a job's state. A resumed worker has to relaunch (about 3-4 minutes).

Config (env or `config.env`): `MOTHER_PREVIEW_ENABLED` (default `1`; `0` makes `up` exit 3,
stops still run), `MOTHER_PREVIEW_BACKEND` (`cli`, the only value), `MOTHER_PREVIEW_STACK_BIN`
(default `preview-stack` on PATH, else `~/Code/preview-stack/bin/preview-stack`),
`MOTHER_PREVIEW_STACK_REF` (`main`), `MOTHER_PREVIEW_WAIT_TIMEOUT` (`540`),
`MOTHER_PREVIEW_STOP_TIMEOUT` (`120`), `MOTHER_PREVIEW_CURL` (`curl`, a test seam),
`MOTHER_PREVIEW_POLL_INTERVAL` (`10`, test seam).

## Works well with

- **Redd** and **Marty** — optional companion agents for test-first and
  refactor phases of red-green-refactor. Cody uses them when available.

## Routing, escalation, and adherence review

### Plan title

The job title comes from the plan's first non-empty line, which must be a `# Title` heading (`#` to `######`, a space, then text). `mother add` refuses a plan that starts with anything else (a note, a blockquote, `#hashtag`) unless `--title TEXT` is given.

### Plan-time routing (`suggested_config`)

Every plan must end with a `suggested_config:` YAML block (inside a fenced
code block). `mother add` rejects plans that lack or have invalid blocks.

```yaml
suggested_config:
  cody:
    model: sonnet          # haiku | sonnet | opus
    effort: high           # low | medium | high | xhigh | max
    rationale: "Multi-file shell work; touches fragile dispatcher path."
  redd:
    model: sonnet
    effort: high
    rationale: "First test harness in repo; tests must drive daemon path."
  marty:
    model: sonnet
    effort: medium
    rationale: "Standard refactor pass."
  perri:
    skip: true             # skip: true means don't spawn this agent
    rationale: "Simple enough for Cody to self-verify."
```

Archie writes this block automatically for you. The model/effort is wired
through to the `claude --model <m>` flag and the `MOTHER_EFFORT` env var that
workers receive. Escalation overrides the block (see below).

### Plans with no PR: `no_pr` and `deliverable: local`

Two optional keys in the same YAML block (siblings of `suggested_config`, not inside it) cover plans that
open no PR. Plans without either key behave exactly as before.

```yaml
no_pr: true            # commits stay on the branch, never pushed: needs >= 1 commit ahead of the base
deliverable: local     # no commit, no push, no PR: the product lives OUTSIDE the repo
```

`deliverable: local` is for rendered music and art packs, research reports, data under an application-support
folder: the plan tells the worker to leave the repo alone. `mother add` accepts `pr` (the default) and `local`,
rejects any other value, and rejects `deliverable: local` together with `no_pr: true` (they are opposites: one
requires commits, the other forbids them) or with a pipeline plan. At the end of the run Mother requires:

- a final result event that reports success (`subtype: success`, no `is_error`, no `api_error_status`), and
- a repo left untouched: a clean `git status` and no commits ahead of the base.

Then the job is `succeeded` with no PR; the `local_deliverable` event (and the `succeeded` event) carry the
worker's final summary, so the origin focus's notice says it succeeded. A dirty tree or commits ahead fail it
`local_deliverable_touched_repo`; a missing or unsuccessful final result fails it `local_deliverable_no_result`;
an unreadable repo state fails it `local_deliverable_check_indeterminate`. Gates and the review wave do not run
for local jobs (there is no code change to judge); worktree teardown proceeds (`proceed:local_deliverable`) and a
`--depends-on` dependent treats a succeeded local job as satisfied.

**What is and is not retried.** A local job's work is invisible to git, so Mother never reconciles or escalates
it on a "nothing reached origin" signal: `no_pr_no_push`, `nonzero_exit_after_result`, `no_commits_on_branch`
and the three `local_deliverable_*` reasons are held (`awaiting` / `operator_hold`, with `mother resume`,
`mother retry`, `mother cancel` spelled out), never re-run on their own. Failures that mean the worker did not
finish keep the normal policy: a nonzero exit with no result or `max_turns` escalates a tier and re-runs from
scratch, rate limits back off, infra hiccups retry once.

**Adherence review** still runs for local jobs. With no diff, Archie judges the worker's final result and the
artefacts the plan names (read-only inspection on disk). A failed review never auto-starts a rework (that would
re-run the whole job): the job goes to `awaiting` / `adherence_blocked` with the notes as its question and an
`awaiting_input` event (`notes`, `summary`). Run `mother resume <id> "<what to fix>"` to rework, or
`mother cancel <id>` to accept the result.

### Failure-tier escalation

When a job fails, the daemon auto-escalates it (if enabled) up a fixed ladder:

```
tier_0: sonnet/medium  →  tier_1: sonnet/high  →  tier_2: sonnet/xhigh  →  tier_3: opus/high
                                               ↑ cap: 2 escalations per job
```

Manual escalation: `mother escalate <id>` (same as auto, but operator-initiated).

Kill switch: `MOTHER_ESCALATION_ENABLED=0` (env var, e.g. in launchd plist).

A rate limit is not a failed attempt. A worker that ends on HTTP 429 (`rate_limited`) or 529 / 503 / other 5xx (`api_overloaded`) is **not** escalated: Mother puts it back to `ready` at the same tier with a `not_before` delay (the API's `retry-after` if it gave one, else 30 s doubling to 300 s, plus up to 20% jitter), and a 429 also pauses every new worker and reviewer start until then (`$MOTHER_ROOT/ratelimit-until`; running jobs are unaffected). `mother list` shows `[BACKOFF 2m]` while a job waits. After `MOTHER_BACKOFF_MAX_S` (900 s) of backing off the job is held `awaiting` for you (`mother resume <id> go` retries now, `mother cancel <id>` gives up). Billing (402) and auth (401/403) errors are held at once. `MOTHER_BACKOFF_ENABLED=0` restores the old routing.

### Plan-adherence review

After a job succeeds and opens a PR, the daemon schedules an adherence review.
Archie (at `opus` tier) reads the original plan, the PR diff, CI status, and
Perri's comments, then emits a structured verdict:

- **pass** — job stays `succeeded`, nothing to do.
- **fail (first attempt)** — job re-queues to `ready` with `activity=cody_rework`;
  Archie's notes are prepended to the next Cody run's prompt.
- **fail (second attempt)** — job transitions to `awaiting` with
  `activity=adherence_blocked`; shows as `?` in the statusline. Run
  `mother resume <id> "<instructions>"` after reviewing the PR, or
  `mother cancel <id>` to abandon it.

`mother list` and `mother status` surface the activity sub-state prominently.

Manual review: `mother adherence-review <id>`.

Kill switch: `MOTHER_ADHERENCE_ENABLED=0`.

### Metrics and cost visibility

Every worker run (succeeded, failed, cancelled, paused, or continuation)
appends a schema-2 JSON line to `~/.mother/metrics/runs.jsonl` with model,
effort, tier, wall_time_seconds, log_size_bytes, pr_url, and — new in this
feature — `tokens_in`/`tokens_out` scoped to *that run's own log slice*
(not the whole job's cumulative log), `by_model`/`by_actor` breakdowns
(main session vs. any redd/marty/perri subagents spawned), `cost_usd`
computed from `lib/rates.json`, and `cost_complete` (false if an unpriced
model was involved). Adherence reviews and pipeline reviewer invocations
get their own rows (`stage: adherence` / `stage: review-<reviewer>`).

A job's `actual_cost_usd` field is the cumulative sum of `cost_usd` across
every one of its `runs.jsonl` rows — always a number, never reset by retry,
escalation, continuation, or adherence rework. `mother list` shows it in a
COST column (`$12.34` terminal, `~$3.10` live while running, `$4.00/10`
when `--max-cost` is set).

Query with `jq` — e.g. `jq -s 'map(.outcome) | group_by(.) | map({outcome: .[0], count: length})' ~/.mother/metrics/runs.jsonl`.

**`mother retro --since 60d|2w|36h|YYYY-MM-DD [--format table|json] [--backfill]`**
prints an 11-table retrospective (outcomes, failure reasons, escalation,
adherence, awaiting, tokens & cost, turns & context, wall-clock, repos
served, teardown backlog, Perri decision mix) assembled from job records,
events, and `runs.jsonl`. `--backfill` parses historical logs for jobs that
predate schema-2 rows into `~/.mother/metrics/usage-backfill.jsonl` (never
`runs.jsonl` itself, so Bishop's reader is unaffected) and is idempotent.

**`mother add --max-cost USD`** is enforced: a job that crosses its cap
pauses (`awaiting`, `paused_reason: cost_cap`) via a `PreToolUse` hook that
blocks further tool calls except `mother await`, with a post-grace
forced-pause fallback if the hook is somehow bypassed. A job with no
`--max-cost` is completely unaffected — no hook, no extra events, no
behavior change. Resume a cost-capped job with
`mother resume <id> --max-cost <usd>|none "<instructions>"`.

**Env vars:**
- `MOTHER_USAGE_CHECK_INTERVAL` (default 120s) — poll-loop live usage/cost-cap check interval.
- `MOTHER_TOKEN_ALERT_THRESHOLD` (default 100,000,000) — cumulative job tokens that trigger one `token_alert` event and a statusline `$!N` count.
- `MOTHER_COST_CAP_GRACE_SECONDS` (default 300) — seconds a job may stay `running` past a `--max-cost` breach before the poll loop force-pauses it.
- `MOTHER_ADHERENCE_EFFORT` (default unset) — `--effort` for the adherence-review Archie call; unset means no flag (unchanged behavior).
- `MOTHER_WORKER_MCP_SCOPE` (default 1) — scope every `claude` invocation's MCP servers to `templates/worker-mcp.json`, dropping the operator's personal MCP connectors from background jobs. `0` restores today's full-config behavior.
- `MOTHER_WORKER_MCP_CONFIG` (default: plugin's `templates/worker-mcp.json`) — override the MCP allowlist file; put servers a background worker genuinely needs here.
- `MOTHER_SHARED_RATES_PATH` (default `~/.claude/model-rates.json`) — where `mother-usage publish-rates` writes the shared rate table (consumed by Bishop).

### Delivery report

`mother delivery --from <when> [--to <when>]` reports how jobs turn into merged PRs. `<when>` is
`14d`, `2w`, `36h` or `YYYY-MM-DD`; dates are UTC days and a `--to` date includes the whole day.
A job is in the report when its `finished_at` is in the range and it matches every filter
(`--branch-prefix`, `--label`, `--project`, `--repo`); live and archived jobs count alike.
`--format json` gives the same data, and `--no-github` skips every `gh` call.

The report writes nothing and caches nothing, so it makes about three `gh` calls per PR. Every
figure says how many items it covers. Anything unreadable is `unknown` (`null` in JSON), never 0.

| Figure | Definition |
|---|---|
| First-pass PR checks | One verdict per PR: the `pull_request` Actions runs on the PR's first head commit, at attempt 1, created between the PR opening and its merge or close. passed / (passed + failed). A check that skipped its work counts as passed. |
| Rework | Every job on a PR after its first (all its jobs, in range or not; a job with no PR URL joins by repo and head branch). Rework inside one job is counted separately. A follow-up that opened its own PR is not recognised. |
| Open to merge | `mergedAt - createdAt` for merged PRs, split by whether a changed path ends in `.swift` (unknown when the 100-file list is cut off and holds none). |
| Job duration | Creation to the later of finish and last event (teardown and other bookkeeping events aside), split into waiting before start, worker, rework, gates, reviews, other and waiting after start. |
| Waiting to merge | Now: open, non-draft PRs whose jobs have all ended, the latest successfully (ignores the range, not the filters). For merged PRs: last job's end to merge. |
| Cost | Per job, per merged PR (all its jobs) and all-in (all report spend / merged PRs). A missing cost is unknown; "at least" marks incomplete or missing amounts. |

## Reliability behaviors

Mother runs unattended for long stretches and the agents it spawns aren't
always well-behaved. A handful of guardrails make the queue's terminal-
state row reflect reality rather than what the agent claimed:

- **Post-result-grace reaper.** stream-json sometimes leaves `claude` in
  `S`-state interruptible sleep after emitting its final `result` event.
  Mother watches the log for the result event, waits
  `MOTHER_RESULT_GRACE_SECONDS` (default 300s) for the wrapper to exit
  on its own, then SIGTERM-then-SIGKILLs it. The wrapper's signal-trap
  forwards to claude so the kill actually lands instead of orphaning it.
- **Idle-timeout reaper.** If the log mtime hasn't advanced in
  `MOTHER_IDLE_REAP_SECONDS` (default 1800s) and we haven't seen a result
  event, the worker is wedged. Reaps to `failed: idle_timeout` so the
  outcome is honest rather than indefinite.
- **Verify-artifact-or-fail.** Before marking `succeeded`, isolation=worktree
  jobs without a captured `pr_url` are checked against
  `git ls-remote origin <branch>`. Branch missing → `failed: no_pr_no_push`
  with `local_commits_ahead_of_base` and `uncommitted_files` counts in
  the event detail. Catches agents that yield mid-work without committing
  or pushing — a failure mode that used to look green in `mother list`.
- **Pause / resume.** Workers can call `mother await --question "..."` to
  hand a question back to the operator without losing their worktree.
  `mother resume <id> "<answer>"` spawns a fresh worker with the answer
  prepended to the original plan; commits and uncommitted edits carry
  forward unchanged. The capabilities preamble teaches agents when to
  pause vs. when to fail-and-retry.

## Backpressure limiter (observe-only)

A central limiter watches Bishop's 5h/7d quota windows, the fleet's measured spend rate and any 429/overload
signals, and records on every tick what it **would** admit, hold or cut: pace against what each window can
sustain, a 15% 5h reserve for interactive sessions, a sharp cut on distress that grows back slowly, and a ramp
after a window reset. In this release it only observes. Dispatch is unchanged (`MOTHER_CONCURRENCY` and the quota
gate still decide). Read `$MOTHER_ROOT/limiter/state.json` and `limiter/decisions.jsonl` (would vs actual, with a
`divergence` list), or `mother-limiter status --json --root ~/.mother`. `MOTHER_LIMITER_MODE=off` turns it off.
Each job also gets a `data_class` (`company`/`personal`) and an expected burn (`limiter.estimate`) at `mother add`.

See it with `mother limiter` (allowed vs effective concurrency, burn vs the sustainable rate, the reserve, the last
distress, and why each waiting job waits; also summarised under `mother status`), `mother limiter signals` (raw
window/pace/`k`/burn values) and `mother limiter report --since 24h` (would vs actual, distress per 10 job-hours,
PASS/FAIL against the validation targets). `mother list` marks a waiting job `[WAIT <code>]`. The validation ramp is in
[`docs/runbooks/limiter-validation.md`](docs/runbooks/limiter-validation.md).

## Quota awareness

Mother can read the user's true rolling 5h / 7d quota state from the
same payload Claude Code already pipes to the statusline. Three behaviors
hang off it once enabled:

- **Pre-dispatch gate** — won't spawn new ready jobs while either window
  is at or over its cap. Held jobs stay `ready`.
- **Mid-flight pause** — running jobs (with no final result yet, not
  already awaiting, no cancel pending) get paused via the same await/
  resume mechanism with `paused_reason: quota_5h|quota_7d` and an
  `auto_resume_at` timestamp.
- **Auto-resume** — paused jobs come back automatically once their
  blocking window has reset and the cache shows quota is genuinely under
  cap.

**Feed.** The gate reads Bishop's `~/.claude/budget-posture.json` first and
falls back to the statusline cache (below) only when Bishop's file is missing,
unparseable or marked `stale_input`. If neither is fresh (30 minutes by mtime)
the gate lets work through and Mother raises a `quota_feed_stale` attention
item. **Switch:** `mother quota status|on|off|off-until-reset` (state in
`$MOTHER_ROOT/quota-gate.json`; `off-until-reset` passes until the first 5h/7d
reset).

The statusline cache is the fallback source. To feed it, add one line to your
statusline that ingests the rate-limit data from Claude Code's per-render JSON
payload:

```bash
# in your statusline.sh, after `input=$(cat)` (or wherever you read stdin):
source "$HOME/Code/mother/plugins/mother/statusline/segment.sh"
mother_capture_rate_limits "$input"
```

Without Bishop or this line there is no fresh feed: the quota check returns
"no signal → no gate" and `quota_feed_stale` is raised.

The cache is only fresh while a Claude Code session is rendering its
statusline. Smart-staleness handling: if a window's `resets_at` has
passed since the cache was written, the window has rolled over and
Mother treats its percentage as 0 — so a stale cache from a closed
session doesn't permanently block dispatch.

To preserve headroom for interactive use, lower the caps:
`MOTHER_QUOTA_CAP_5H_PCT=70` reserves the top 30% of your 5h window.

## Environment variables

Defaults preserve current behavior — every variable is optional.

| Variable | Default | Purpose |
|---|---|---|
| `MOTHER_ROOT` | `$MOTHER_LIVE_ROOT`, else `$HOME/.mother` | State dir (jobs, events, logs, locks). Workers are given the live path as `MOTHER_LIVE_ROOT`, not `MOTHER_ROOT` (see [State safety](#state-safety-and-backups)) |
| `MOTHER_BACKUP_ENABLED` | `1` | Runner backs up the state tree on a timer (`0` to disable) |
| `MOTHER_BACKUP_INTERVAL` | `3600` | Seconds between backup attempts (an attempt is skipped when nothing changed) |
| `MOTHER_BACKUP_MAX_AGE` | `21600` | Take a backup at least this often even if nothing changed (`0` = never skip) |
| `MOTHER_BACKUP_ARCHIVE_INTERVAL` | `86400` | `archive/` is backed up separately, only when it changed, at most this often |
| `MOTHER_BACKUP_WARN_GB` | `5` | `mother doctor` / `backup list --summary` warn when backups exceed this |
| `MOTHER_BACKUP_DIR` | macOS: `~/Library/Application Support/Mother/backups`; else `${XDG_STATE_HOME:-~/.local/state}/mother/backups` | Where backups go. Must be outside `$MOTHER_ROOT` |
| `MOTHER_BACKUP_KEEP_HOURS` / `MOTHER_BACKUP_KEEP_DAYS` | `12` / `14` | Keep every backup from the last N hours, then one per UTC day for N days |
| `MOTHER_BACKUP_LOGS` | `0` | `1` includes `logs/` in backups (large) |
| `MOTHER_WORKER_AGENT` | (auto) | Force a specific worker agent name |
| `MOTHER_PREAMBLE_PATH` | `<plugin>/templates/preamble.md` | Capabilities preamble prepended to every worker's prompt; point at `/dev/null` to disable |
| `MOTHER_CONCURRENCY` | `2` | Max parallel jobs. Any `MOTHER_*` variable can also be set in `$MOTHER_ROOT/config.env` (`KEY=VALUE` lines; the environment wins) — unlike a hand-edited launchd plist, that survives `mother daemon install`. `mother status` shows the effective value and its source |
| `MOTHER_HEAVY_XCODE_LIMIT` | `1` | Heavy-build turnstile (`mother heavy`): concurrent slots for the `xcode` pool, shared by the `xcode` and `swift` classes. `0` = unlimited. A non-integer falls back to the default with a warning. See [`docs/runbooks/heavy-slots.md`](docs/runbooks/heavy-slots.md) |
| `MOTHER_HEAVY_RUST_LIMIT` / `MOTHER_HEAVY_HEAVY_LIMIT` | `2` / `2` | Slots for the `rust` and `heavy` pools (`0` = unlimited) |
| `MOTHER_HEAVY_MAX_WAIT_S` | `2700` | Longest `mother heavy` waits for a slot before giving up with exit 75 (the command is not run); `--timeout` overrides per call |
| `MOTHER_HEAVY_POLL_S` | `2` | Seconds between slot checks while waiting (decimals allowed) |
| `MOTHER_HEAVY_GATES` | `1` | Run local quality gates whose command matches `MOTHER_HEAVY_GATE_PATTERNS` through the turnstile; `0` disables. A gate whose slot wait times out is `unavailable` (`heavy_slot_timeout`), never `failed` |
| `MOTHER_HEAVY_GATE_PATTERNS` | `xcodebuild`, `swift test\|build`, `cargo [+toolchain] test\|build\|clippy\|nextest` | `;`-separated `class=ERE` pairs matched against a local gate's command; first match wins |
| `MOTHER_HEAVY_GATE_MAKE_TARGETS` | (empty) | Space-separated `make` targets classed `heavy` in gates. Leave out remote offload targets such as `ci-remote` |
| `MOTHER_HEAVY_GATE_MAX_WAIT_S` | half the check's `timeout_s` | Slot wait bound inside a gate (capped at `MOTHER_HEAVY_MAX_WAIT_S`, kept below the check's timeout) |
| `MOTHER_CODE_ROOT` | `~/Code` | Folder whose children are your repos: `mother add` defaults `--repo-path` to `<root>/<repo>`, and `mother gc` scans `<root>/*/target`. A leading `~` is expanded. Set it in `config.env` to make it durable |
| `MOTHER_POLL_INTERVAL` | `2` | Daemon tick interval (seconds) |
| `MOTHER_SHUTDOWN_GRACE` | `30` | Seconds the daemon waits for children before exiting |
| `MOTHER_ORPHAN_GRACE` | `60` | Seconds before treating a `running` job with no `worker_pid` as crashed |
| `MOTHER_RESULT_GRACE_SECONDS` | `300` | Wait this long after the agent's `result` event before reaping the wrapper |
| `MOTHER_IDLE_REAP_SECONDS` | `1800` | Reap workers whose log hasn't moved in this long |
| `MOTHER_ARCHIVE_INTERVAL` | `3600` | Seconds between automatic archive sweeps |
| `MOTHER_ARCHIVE_OLDER_THAN` | `30` | Days before terminal-state jobs are archived |
| `MOTHER_TEARDOWN_ENABLED` | `1` | Remove Mother-created worktrees/containers when a job's PR is merged or closed |
| `MOTHER_TEARDOWN_DOCKER_ENABLED` | `1` | Include the job-scoped docker sweep in teardown |
| `MOTHER_TEARDOWN_MAX_DEFERRALS` | `30` | Stalled deferrals (gh/docker unreachable, races, worktree errors — a still-open PR doesn't count) before a teardown is flagged for attention (never auto-deleted) |
| `MOTHER_TEARDOWN_ALLOW_UNSAFE` | `0` | Restore unconditional force-removal, bypassing the unrecovered-work guard (uncommitted changes or commits on no remote) below |
| `MOTHER_MIN_FREE_GB` | `20` | Pause dispatch (never running jobs) while the volume holding the next job's repo has less than this many GB free; shows as a `low_disk` needs-attention item and triggers one `mother gc` sweep (at most every `MOTHER_LOWDISK_GC_INTERVAL`, default 600s). `0` disables. Resumes automatically |
| `MOTHER_TM_EXCLUDE_WORKTREES` | `1` | macOS stopgap: right after creating a job worktree (and its per-job scratch dir `$MOTHER_ROOT/tmp/<id>`) run `tmutil addexclusion <path>` (sticky, no `-p`, no sudo; never the main checkout). Best-effort, bounded, never fails the job; logs a `tm_excluded` event. Keeps worktree churn out of backups but does **not** stop local snapshots pinning deleted worktrees (see next row). `0` disables. Goes away when worktrees leave the laptop (the cluster) |
| `MOTHER_SNAPSHOT_THIN_BELOW_GB` | `40` | macOS stopgap: Time Machine local snapshots are whole-volume and pin every deleted worktree and build output (2026-11-07: free space fell ~150 GB to 12 GB in a day at 5-wide; `tmutil thinlocalsnapshots / 999999999999 4` freed ~119 GB). Below this much free disk the runner thins them in the background (`tmutil thinlocalsnapshots / 999999999999 4`, 120s watchdog, never `deletelocalsnapshots`, never blocks dispatch), at most every `MOTHER_SNAPSHOT_THIN_INTERVAL` (default 1800s; failures back off to the same interval). Result is logged and shown in `mother status` ("Last snapshot thin"). Separate from, and higher than, `MOTHER_MIN_FREE_GB` (the dispatch pause). `0` disables |
| `MOTHER_BACKOFF_ENABLED` | `1` | Rate limits (429) and overloads (529/503/5xx) back off at the same tier instead of escalating; billing/auth errors hold. `0` restores the old routing (they escalate) |
| `MOTHER_BACKOFF_BASE_S` / `MOTHER_BACKOFF_CAP_S` | `30` / `300` | First backoff delay (doubles each time) and its ceiling. A `retry-after` from the API wins |
| `MOTHER_BACKOFF_JITTER_PCT` | `20` | Random extra delay, 0..N% of the base |
| `MOTHER_BACKOFF_RETRY_AFTER_MAX_S` | `3600` | Ceiling on a `retry-after` the API gives, so a bogus value cannot stall the queue |
| `MOTHER_BACKOFF_MAX_S` | `900` | Wall-clock a job may spend backing off (since `backoff_first_at`) before it is held for the operator; also the longest a reviewer waits on the shared pause |
| `MOTHER_LENSES_OBSERVE_FIX` | `1` | In `lenses.mode: observe`, blocking review findings get one answer turn (`mother finding answer`), and findings still unanswered hold the job `review_hold` ("Do not merge yet: ..."). `0` turns off the turn, the hold and the PR-body review block; the outcome is still recorded and shown (`mother list` / `status`, the `succeeded` event) |
| `MOTHER_REVIEW_RATELIMIT_RETRIES` | `2` | Re-spawns of a rate-limited lens / pipeline reviewer (each after waiting on the pause) before it is recorded as an error |
| `MOTHER_GOCACHE_MAX_GB` | `10` | `mother gc` runs `go clean -cache` when the Go build cache is larger than this and no job is running |
| `MOTHER_GC_ENABLED` | `1` | Run `mother gc` in the hourly sweep and on low disk (`0` to disable) |
| `MOTHER_CARGO_TARGET_PURGE` | `1` | `mother gc` deletes the `target/` of a Cargo job worktree once every job on it is `succeeded`/`failed`/`cancelled` (none adherence-pending or in pipeline review). `0`/`false`/`no`/`off` (or any unrecognised value) only reports |
| `MOTHER_CARGO_TARGET_IDLE_MINUTES` | `10` | A worktree `target/` with anything modified within this many minutes is kept |
| `MOTHER_CARGO_TARGET_PURGE_EXCLUDE` | (empty) | Job `repo` names (space or comma separated) whose worktree `target/` dirs are never purged |
| `MOTHER_RECONCILE_ENABLED` | `1` | Let the daemon try `mother reconcile --auto` on a failed job before escalating it |
| `MOTHER_BISHOP_POSTURE_FILE` | `~/.claude/budget-posture.json` | Primary quota feed (Bishop) |
| `MOTHER_QUOTA_FEED_MAX_AGE_S` | `1800` | A feed file older than this (mtime) is stale |
| `MOTHER_RATE_LIMIT_CACHE` | `$MOTHER_ROOT/rate-limits.json` | Fallback: where the statusline writes 5h/7d quota state |
| `MOTHER_QUOTA_CAP_5H_PCT` | `90` | Refuse new dispatches when the 5h window is at or over this percentage |
| `MOTHER_QUOTA_CAP_7D_PCT` | `90` | Same for the 7d window |

### State safety and backups

Mother's state tree is plain files and irreplaceable, so three independent layers protect it:

1. **Live marker + delete guard.** `$MOTHER_ROOT/.mother-live` marks the real tree. Every recursive delete in
   Mother goes through `safe_rm_tree`, which refuses `/`, `$HOME` and any directory that is or contains the marker.
2. **Workers never get the real path as `MOTHER_ROOT`.** They get `MOTHER_LIVE_ROOT`; Mother's own commands
   resolve `${MOTHER_ROOT:-${MOTHER_LIVE_ROOT:-$HOME/.mother}}`, tests set a temp `MOTHER_ROOT`.
3. **Rotating backups outside the tree**, taken by the runner hourly (skipped when nothing changed):

```
mother backup now                    # take a backup immediately, then prune
mother backup list                   # newest first, with size and job count, plus a size/age summary
mother backup list --summary         # just the summary (count, total size, newest age, bytes written in 24h)
mother backup restore <file> [--yes] # refuses while the runner is running (mother daemon stop first)
```

`archive/` is stored in its own `mother-archive-<ts>.tar.gz`; restoring a state backup also restores the matching
archive backup, and older single-file backups (with `archive/` inside) still restore as before.
Restore moves the current `jobs/ events/ archive/ ...` to `$MOTHER_ROOT/.pre-restore-<ts>/` before extracting;
nothing is deleted. Details in `docs/design.md` ("State safety").

**Restore gap:** archiving moves jobs from `jobs/` into `archive/`. A job archived after the last archive tarball (up to 24h under `--auto`) is in neither the newest state backup nor its paired archive, so restoring the newest backup drops it; an older retained backup (dailies, up to 14 days) still has it. `mother backup restore` prints a `note:` when the paired archive tarball is more than 1h older than the state backup, and `mother doctor` shows the newest archive tarball's age.

With `archive/` changing daily, up to about 15 archive tarballs (about 160 MB each, about 2.4 GB) can be retained, so the steady-state total is about 3-4.5 GB.

### Archiving

- `mother archive <id> [--dry-run]` archives exactly one terminal-state job
  (`succeeded`, `failed`, `cancelled`) now, ignoring its age, and runs its
  worktree/docker teardown. This is what Ctrl-D does in the fzf popup.
- `mother archive [--older-than DAYS] [--dry-run]` is the bulk sweep the daemon
  runs hourly: it archives **every** eligible terminal job older than `DAYS`
  (integer, default 30; `0` = everything finished), including jobs enqueued by
  other sessions. Prefer the single-id form to clean up your own jobs.

Resource teardown rides along with the archive sweep (`mother archive`,
whether the daemon's periodic sweep or a one-off `mother archive <id>`):
once a job's PR is merged or closed (or the job never opened one), Mother
removes its worktree and any docker resources scoped to it. While the PR is
still open — or its disposition can't be determined — teardown defers and
queues a retryable record under `$MOTHER_ROOT/teardown-pending/`, surfaced
by `mother teardowns`. Archiving itself is never blocked by a deferred
teardown.

Before removing a worktree, teardown also checks whether it's actually safe
to: uncommitted/untracked changes, or commits that exist on no remote at all,
defer teardown with reason `unsafe_worktree` instead of destroying work that
can't be recovered. A job whose branch has picked up a *new* open PR since
Mother last looked (even if the `pr_url` it originally recorded has since
been merged or closed) similarly defers as `pr_open_live`. A job whose worker
shipped real work that Mother failed to detect can be recovered without a
re-run via `mother reconcile <id> [--pr-url URL] [--auto] [--yes]` — see
`CLAUDE.md`'s "PR detection" section for the full contract. A PR URL that only
appears in a worker's transcript (a doc it read, `gh pr list` output) is never
recorded on its own: scraped URLs must be tied to the job by head branch or
commit content, or they are dropped with a `pr_url_rejected` event (transient `gh` failures are
flagged `transient: true` and retried rather than dropped for good).

Teardown eligibility is independent of `MOTHER_ARCHIVE_OLDER_THAN`: the
bulk sweep gives every terminal job a teardown attempt on every pass,
regardless of age, and only its JSON *record* waits for the age cutoff
before moving into `archive/YYYY-MM/`. A job's worktree can be gone within
the hour its PR merges even though the record it belongs to won't archive
for another 30 days.

### Teardown without Docker, and disk hygiene

Worktree removal does not need Docker, so an unreachable Docker daemon no
longer blocks it: teardown removes the worktree (the same unsafe-worktree and
race checks apply) and parks the job as `docker_unreachable_worktree_done`
with `docker_pending: true`. A later `mother teardowns --drain` or the hourly
sweep retries only the Docker part. `mother teardowns` and `mother status`
say "worktree removed; docker pending". After a worktree is removed, any
leftover non-git directory (ignored/generated files) is deleted too; if that
fails (e.g. root-owned files from a container) a `teardown_residue` event and
a needs-attention item name the path and a suggested
`docker run --rm -v <dir>:/x alpine rm -rf /x/<sub>` command. Mother never
runs sudo.

`mother gc [--dry-run]` is the hygiene sweep (also run hourly with the archive
sweep and, rate-limited, when dispatch is paused for low disk). It removes
Xcode DerivedData folders whose `WorkspacePath` no longer exists, runs
`go clean -cache` when the Go cache exceeds `MOTHER_GOCACHE_MAX_GB` and no job
is running (it skips, with a logged reason, when `go` is unavailable — e.g. an
asdf shim with no version set), removes `$MOTHER_ROOT/tmp/<job-id>` for jobs
that no longer have a live record, deletes the `target/` of a Cargo job worktree
once no live job uses it (every job on it finished, none adherence-pending or in
pipeline review, nothing in it touched for `MOTHER_CARGO_TARGET_IDLE_MINUTES`; a
resumed or reworked job whose `target/` was reclaimed rebuilds cold), and reports
(never touches) main-checkout Cargo `target/` dirs over 10 GB. `mother status`
and the low-disk message show how much disk Rust build dirs hold. Every worker runs with a job-scoped
`TMPDIR=$MOTHER_ROOT/tmp/<job-id>`, removed at teardown. `/private/tmp` is
never swept.

## Design

See [`docs/design.md`](docs/design.md) for the full architecture: data model,
event lifecycle, file layout, phased build.

## License

MIT — see [`LICENSE`](LICENSE).
