# Heavy slots: heavy local builds take turns

`mother heavy` is a **turnstile, not a scheduler**. One developer Mac runs several interactive Claude
sessions and up to `MOTHER_CONCURRENCY` Mother jobs. When their gates, workers and reviewers all start
`xcodebuild`, `swift test` or a big `cargo` build at once, the load average climbs past 5 and the disk fills
with build trees. The turnstile queues those commands for a few slots per class and leaves everything else
alone. There are no priorities, no preemption and no load sensing. It can never block work through its
own failure: if the slot tree is unusable, the command runs unslotted.

Code: `plugins/mother/bin/mother-heavy-slot` (the helper) and `plugins/mother/lib/heavy_slot.sh` (layout,
staleness, status). Gate hook: `plugins/mother/lib/gates.sh`.

## Classes, pools and limits

| Class | Pool | Limit (env or `config.env`) | Default |
|---|---|---|---|
| `xcode` | `xcode` | `MOTHER_HEAVY_XCODE_LIMIT` | 1 |
| `swift` | `xcode` (shared) | `MOTHER_HEAVY_XCODE_LIMIT` | 1 |
| `rust` | `rust` | `MOTHER_HEAVY_RUST_LIMIT` | 2 |
| `heavy` | `heavy` | `MOTHER_HEAVY_HEAVY_LIMIT` | 2 |

`swift` shares the `xcode` pool on purpose. SwiftPM and `xcodebuild` drive the same `swift-frontend`
compiler, each saturates every core and both write large build trees, so one of each running together is
exactly the overload this removes. The holder records the class it asked for, so status still shows
`swift`. Splitting them later is a one-line change to the pool map (`mother_heavy_pool`).

A limit of `0` means unlimited: the command runs at once, with no slot and no ticket. A non-integer limit
falls back to the default with one warning line.

Other knobs: `MOTHER_HEAVY_MAX_WAIT_S` (default 2700 = 45 min), `MOTHER_HEAVY_POLL_S` (default 2; decimals
allowed), and the gate knobs below. The environment wins over `config.env`. Example
`$MOTHER_ROOT/config.env`:

```
MOTHER_HEAVY_XCODE_LIMIT=1
MOTHER_HEAVY_RUST_LIMIT=1
MOTHER_HEAVY_MAX_WAIT_S=1800
MOTHER_HEAVY_GATE_MAKE_TARGETS=test-mac test-ios
```

## Using it from a session or an agent

```
mother heavy xcode -- xcodebuild -scheme App test
mother heavy swift -- swift test
mother heavy rust  -- cargo test --workspace
mother heavy heavy --note "archive" -- ./scripts/archive.sh
```

`mother-heavy-slot <class> [--timeout SECS] [--note TEXT] -- <command...>` is the same thing. The command's
exit status and stdin pass through.

- When it has to wait it prints one line, `waiting for heavy slot xcode: held by job <id> for 93s, 1 ahead
  in queue`, then `got heavy slot xcode after 120s`. The uncontended path prints nothing.
- Waiters are served in arrival order (tickets, second resolution), and a waiter starts within
  `MOTHER_HEAVY_POLL_S` + 1 s of a slot being released.
- **Exit 75**: the wait outlived `--timeout` (default `MOTHER_HEAVY_MAX_WAIT_S`) and the command did **not**
  run. Set `MOTHER_HEAVY_STATUS_FILE=<path>` to get `timeout` written there, so you can tell the helper's
  75 from a command that itself exits 75. `--timeout 0` tries once and never waits.
- **Exit 64**: usage error (unknown class, missing `--`).
- INT, TERM and HUP are forwarded to the command **and all its descendants** (a gate runs
  `bash -c "<run>"`, so the build is a grandchild). Whatever is still running after 10 s gets `kill -9`;
  only then is the slot released, and the helper exits `128 + signo`.
- **Re-entrancy**: the helper exports `MOTHER_HEAVY_HELD` (a comma list of pools). A nested request for a
  pool already held runs straight away, so a repo script that wraps itself in `mother heavy` cannot
  deadlock a limit-1 pool. **Don't nest different classes** (`mother heavy rust -- mother heavy xcode --
  ...`): the outer slot is held while the inner one waits, which wastes a slot and can deadlock two such
  nestings against each other (one process holding xcode and wanting rust, another holding rust and wanting
  xcode, each waits until its `--timeout` runs out and exits 75).

For agents and sessions outside this repo, paste this line into the agent definition:

> Heavy local commands (xcodebuild, swift test/build, big cargo builds, archives) must go through the
> turnstile: `mother heavy xcode -- xcodebuild ...`, `mother heavy swift -- swift test`,
> `mother heavy rust -- cargo test`, `mother heavy heavy -- <cmd>`. If it prints `waiting for heavy
> slot`, wait; do not kill other holders. Exit 75 means the slot wait timed out and the command did not run.

## How gates use it

In `mother_gates_run`, a **local** check (`where: any`) whose `run` text matches a pattern runs as
`mother-heavy-slot <class> --timeout <wait> --note "gate <name>" -- bash -c "<run>"`. Sandbox checks
(`where: sandbox`) run remotely and are never slotted. A check that matches nothing runs exactly as before.

- Patterns: `MOTHER_HEAVY_GATE_PATTERNS`, `;`-separated `class=ERE` pairs matched with `grep -E` against
  the whole command; the first match wins. The defaults match `xcodebuild` (xcode), `swift test|build`
  (swift) and `cargo [+toolchain] test|build|clippy|nextest` (rust). `MOTHER_HEAVY_GATE_MAKE_TARGETS`
  (space-separated, empty by default) adds `make <target>` as `heavy`. Don't list remote offload targets
  such as `ci-remote`: they run in a remote sandbox and need no local slot.
- Opt out: `MOTHER_HEAVY_GATES=0`.
- Wait bound: `MOTHER_HEAVY_GATE_MAX_WAIT_S` if set, else half the check's `timeout_s`. It is capped at
  `MOTHER_HEAVY_MAX_WAIT_S` and kept below the check's timeout. The check's watchdog is `timeout_s` **plus**
  the wait bound, so waiting for a slot never takes time from the command: it always gets its full
  `timeout_s`. The slot wait still counts against the job's total gate budget (`budget_minutes`, enforced in
  `mother-run-job`).
- Side effect: a heavy gate that did NOT wait also gets up to `timeout_s + wait` (default 1.5x, up to about
  1.9x) before it is killed. A truly hung uncontended gate is therefore reported later, or ends as
  `incomplete` (`gates_timeout`) against the total gate budget instead of `failed`.
- A slot wait that times out records the check as `unavailable` with `unavailable_reason:
  heavy_slot_timeout`, so the gate run is `incomplete`, **not failed**. Waiting is not a code failure, and
  a `failed` result would send the worker off to "fix" code that is fine.
- If the check's watchdog `kill -9`s the gate's process tree, the helper cannot release its slot. The slot
  is then stale (dead owner) and the next waiter reclaims it. That is the designed path.

## What the status commands show

All three are pure reads of the slot tree: no reclaim, no pruning.

- `mother status`: one line after the runner-loop line, for example
  `heavy slots: xcode 1/1 (job abc, swift test, 1m33s; 2 waiting), rust 0/2, heavy 0/2`.
  `mother status --format json` has the full object under `heavy_slots`.
- `mother heavy status [--format text|json]`: per pool, the limit, every holder (job id or label, class,
  pid, age, `STALE` when its owner is gone) and every waiter, then `slot dir writable: yes|no`.
- `mother doctor`: the same table, plus one `stale: ... fix: mother heavy prune` line per stale entry.

## Clearing a stuck slot safely

- **Stale entries clear themselves.** A slot whose owner pid is dead, or alive with a different start
  time (pid reuse), is reclaimed by the next waiter. A slot dir with no owner file yet (an acquirer that
  died between `mkdir` and writing its owner) is reclaimed once a waiter has seen it ownerless for 5 s.
  `mother heavy prune` removes stale slots and tickets on demand and prints what it removed, or why it
  could not (a slot dir holding other files, such as a `.DS_Store`, cannot be reclaimed: remove that file
  by hand; until then the helper runs that pool's commands unslotted with a warning).
- **Ownerless dirs above a lowered limit** (rust 2 -> 1, a SIGKILL between the owner removal and the `rmdir`)
  are reclaimed on the same 5 s rule as any other; `mother heavy prune` removes an empty ownerless dir whose
  mtime is older than the grace period, and `mother doctor` lists it as stale. A malformed or empty waiter
  ticket older than the grace period is removed the same way.
- **A killed caller.** The helper watches its parent (`MOTHER_HEAVY_PARENT_POLL_S`, default 2 s). If the
  process that started it dies (a Bash tool call that timed out, a gate watchdog's `kill -9`), the helper
  stops the command's tree, frees the slot or ticket and exits 129. Prefer `--timeout` below the tool
  timeout so the exit is a clean 75.
- A second TERM while the helper is stopping the command is ignored: the slot is held until the command is gone.
- **A live holder is never stolen**, not by the helper, `prune`, `status` or `doctor`. If one has run too
  long, find its pid in `mother heavy status` and decide whether that build should stop. If so, stop
  **that one process** yourself, by exact pid (`kill <pid>`). The helper forwards the signal to its command
  and releases the slot. Never `pkill` by pattern, and never delete a slot dir by hand while its owner is
  alive.

## Fail-open rule and the log

If the pool dir, a slot or a ticket cannot be created (permissions, full disk, read-only volume), the
helper prints one `heavy slot <pool>: unavailable (<reason>); running unslotted` warning and runs the
command anyway, passing its exit status through.

Everything lives under `$MOTHER_ROOT/runner/heavy-slots/` (`runner/` is not backed up):

```
<pool>/slot-<i>/owner        a held slot (i = 1..limit); one TAB-separated line:
                             pid  lstart  epoch  class  job_id  label
                             (lstart: `ps -o lstart=` with TZ/locale pinned on macOS;
                             `proc:<starttime>` from /proc/<pid>/stat on Linux, where procps
                             lstart can jitter by a second between calls)
<pool>/waiters/<epoch>-<pid> a waiter's ticket (same fields)
<pool>/.reclaim/             short per-pool mutex held while a stale slot is removed
log, log.1                   acquired / released / timeout / reclaimed / unslotted lines (256 KB, one rotation)
```

Log line format: `<ISO-UTC> <event> pool=<p> class=<c> pid=<pid> job=<id|-> label=<label> [waited=<n>]
[held=<n>] [why=<w>]`. `why` on `reclaimed` is `dead`, `pid-reuse` or `ownerless`.

## Limits of the design

- **Worker mode.** In cluster worker mode (`MOTHER_DISPATCH_MODE=worker`) a job's gates run with
  `MOTHER_ROOT` set to the worker's mirror, so their slots live in the mirror's `runner/heavy-slots/`,
  separate from the live root that interactive sessions use. Slots are machine-wide only under legacy
  dispatch (the default). Sharing one tree across roots is a follow-up.
- **Config changes.** Gate helpers inherit the `MOTHER_HEAVY_*` values the runner loaded from `config.env`
  when it started (the environment wins), while sessions read the file each time. After editing a limit,
  restart the daemon so both agree.
- **A stopped waiter.** A waiter suspended with Ctrl-Z keeps its place at the head of the queue (its pid is
  alive) and blocks those behind it until it is resumed or killed.
- **FIFO resolution** is one second (ticket names are `<epoch>-<pid>`).

## Accepted races

Removal of a stale slot happens under the per-pool `.reclaim` mutex, with the owner re-read and
re-checked inside it, so two waiters cannot both reclaim the same slot. The mutex is itself reclaimed when
its owner dies, and two waiters that both find a stale **mutex** at the same moment can race: one removes
it and takes a fresh one, the other (acting on its earlier read) removes that fresh one, and both are in
the critical section together. That needs a reclaimer to have died inside a millisecond-long critical
section and two waiters polling at the same instant. Even then, each still re-checks that the slot is stale
before removing it, so a live holder is lost only if a new acquirer takes the slot in the microseconds
between one reclaimer's removal and the other's.

An acquirer writes its owner line just after its `mkdir`, without the mutex. A waiter removes a slot that
has had no owner for 5 s; if the acquirer was stalled (SIGSTOP, host sleep) for those 5 s and writes its
owner between the waiter's re-check and its `rm`, the acquirer runs believing it holds a slot that is
gone. This needs a multi-second stall inside a window of a few instructions.
