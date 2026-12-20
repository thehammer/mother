#!/usr/bin/env bash
# heavy_slot.sh — a turnstile for heavy local builds (xcodebuild, swift test/build, big cargo builds).
# shellcheck shell=bash
#
# Sourced by bin/mother-heavy-slot (the helper that waits for a slot and runs the command) and bin/mother
# (`mother heavy status|prune`, the `heavy slots:` line of `mother status`, the table in `mother doctor`).
# Needs lib/proc.sh (mother_proc_start). Does not set shell options; bash 3.2, `set -u` safe.
#
# Not a scheduler: heavy commands queue for a few slots per pool, nothing else is touched, and a failure
# of the turnstile itself never blocks the command (the helper fails open and runs it unslotted).
#
# Classes map to pools (`swift` shares the `xcode` pool: SwiftPM and xcodebuild drive the same compiler,
# and each saturates every core):
#   xcode, swift -> xcode   MOTHER_HEAVY_XCODE_LIMIT  (default 1)
#   rust         -> rust    MOTHER_HEAVY_RUST_LIMIT   (default 2)
#   heavy        -> heavy   MOTHER_HEAVY_HEAVY_LIMIT  (default 2)
# A limit of 0 means unlimited (no slot, no ticket).
#
# On-disk layout, all under ${RUNNER_DIR:-<root>/runner}/heavy-slots/ (<root> = MOTHER_ROOT, else
# MOTHER_LIVE_ROOT, else ~/.mother); nothing is written anywhere else:
#   <pool>/slot-<i>/owner      a held slot, i = 1..limit (acquire = `mkdir` of the lowest free index, then an
#                              O_EXCL create of owner, which decides the winner because uutils `mkdir` is not
#                              exclusive; so two acquirers can never both get the N-th slot). owner = one TAB-separated
#                              line: pid lstart epoch class job_id label (pid = the helper's own pid,
#                              lstart = mother_proc_start: `ps -o lstart=` with TZ/locale pinned on
#                              macOS, `proc:<starttime>` from /proc on Linux; job_id = MOTHER_JOB_ID or -)
#   <pool>/waiters/<epoch10>-<pid>   a waiter's ticket (same fields); live tickets are served in name order
#   <pool>/.reclaim/owner      short per-pool mutex held while a stale slot is re-checked and removed
#   log, log.1                 one line per acquired/released/timeout/reclaimed/unslotted (256 KB, 1 generation)
#
# INVARIANT: a slot whose owner pid is alive with the recorded lstart is NEVER removed, by anyone.
# A slot is stale when its owner pid is dead or alive with another lstart (pid reuse). A slot dir with no
# readable owner is being created; a waiter reclaims it only after seeing it ownerless for the grace period.
# Reclaim takes the mutex, re-reads the owner and re-checks staleness before `rm -f owner; rmdir`.
# Anything uncertain (ps failed, unreadable lstart) counts as live. A slot above a lowered limit keeps
# counting against the pool until its holder finishes. A stale slot that cannot be removed (a stray file,
# another user's dir) makes the helper fail open rather than wait on it.
#
# Pure reads (no writes, no reclaim): mother_heavy_slots_json, mother_heavy_slots_text, mother_heavy_pool,
# mother_heavy_limit, _heavy_is_stale.

_HEAVY_POOLS="xcode rust heavy"
_HEAVY_ROOT_DIR="" HEAVY_LOG_TS=""
_HEAVY_LOG_MAX=262144

# mother_heavy_root — the slot tree.
mother_heavy_root() {
    local root="${MOTHER_ROOT:-${MOTHER_LIVE_ROOT:-$HOME/.mother}}"
    printf '%s/heavy-slots' "${RUNNER_DIR:-$root/runner}"
}

# _heavy_root — sets _HEAVY_ROOT_DIR once per process (every path below is built from it; no fork per use).
_heavy_root() {
    [ -n "${_HEAVY_ROOT_DIR:-}" ] || _HEAVY_ROOT_DIR=$(mother_heavy_root)
}

# mother_heavy_pool <class> — the pool a class uses; 1 for an unknown class.
mother_heavy_pool() {
    case "${1:-}" in
        xcode|swift) echo xcode ;;
        rust)        echo rust ;;
        heavy)       echo heavy ;;
        *)           return 1 ;;
    esac
}

# mother_heavy_pool_classes <pool> — the classes that share a pool, space-separated.
mother_heavy_pool_classes() {
    case "$1" in
        xcode) echo "xcode swift" ;;
        *)     echo "$1" ;;
    esac
}

# mother_heavy_limit <pool> [quiet] — the pool's slot count (0 = unlimited). A non-integer value falls
# back to the default with one warning line on stderr (none with `quiet`).
mother_heavy_limit() {
    local pool="$1" var def val
    case "$pool" in
        xcode) var=MOTHER_HEAVY_XCODE_LIMIT def=1 ;;
        rust)  var=MOTHER_HEAVY_RUST_LIMIT  def=2 ;;
        *)     var=MOTHER_HEAVY_HEAVY_LIMIT def=2 ;;
    esac
    eval "val=\${$var:-}"
    case "$val" in
        '') val=$def ;;
        *[!0-9]*)
            [ "${2:-}" = quiet ] || echo "heavy slot: $var='$val' is not an integer; using $def" >&2
            val=$def ;;
    esac
    echo $((10#$val))
}

# _heavy_int <value> <default> — <value> if it is a non-negative integer, else <default>.
_heavy_int() {
    case "${1:-}" in ''|*[!0-9]*) echo "$2" ;; *) echo $((10#$1)) ;; esac
}

# _heavy_label <text> — tabs/newlines to spaces, at most 80 characters, never empty.
_heavy_label() {
    local l="$1"
    l="${l//$'\t'/ }"; l="${l//$'\n'/ }"; l="${l//$'\r'/ }"
    l="${l:0:80}"
    printf '%s' "${l:--}"
}

# _heavy_owner_line <class> <label> [<epoch>] — this process's owner line (pid = $$), newline-terminated.
_heavy_owner_line() {
    local ls; ls=$(mother_proc_start "$$")
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$$" "${ls:--}" "${3:-$(date +%s)}" "$1" "${MOTHER_JOB_ID:--}" "$2"
}

# _heavy_parse <owner-line> — sets HO_PID HO_LSTART HO_EPOCH HO_CLASS HO_JOB HO_LABEL; 1 when malformed.
_heavy_parse() {
    local rest="$1" t=$'\t'
    HO_PID="" HO_LSTART="" HO_EPOCH="" HO_CLASS="" HO_JOB="" HO_LABEL=""
    case "$rest" in *"$t"*"$t"*"$t"*"$t"*"$t"*) ;; *) return 1 ;; esac
    # Plain parameter expansion: no fork, and no here-doc temp file (bash 3.2 writes those to TMPDIR).
    HO_PID="${rest%%"$t"*}";    rest="${rest#*"$t"}"
    HO_LSTART="${rest%%"$t"*}"; rest="${rest#*"$t"}"
    HO_EPOCH="${rest%%"$t"*}";  rest="${rest#*"$t"}"
    HO_CLASS="${rest%%"$t"*}";  rest="${rest#*"$t"}"
    HO_JOB="${rest%%"$t"*}";    rest="${rest#*"$t"}"
    # shellcheck disable=SC2034  # read by callers
    HO_LABEL="${rest%%"$t"*}"
    case "$HO_PID" in ''|*[!0-9]*) return 1 ;; esac
    case "$HO_EPOCH" in ''|*[!0-9]*) return 1 ;; esac
    return 0
}

# _heavy_read <file> — prints the first line of an owner/ticket file (nothing if unreadable).
_heavy_read() {
    local line=""
    [ -f "$1" ] && IFS= read -r line <"$1" 2>/dev/null
    printf '%s' "$line"
}

# _heavy_pid_alive <pid> — kill -0, falling back to ps for a pid we may not signal (another user).
_heavy_pid_alive() {
    kill -0 "$1" 2>/dev/null && return 0
    [ -n "$(ps -o pid= -p "$1" 2>/dev/null)" ]
}

# _heavy_is_stale <owner-line> — 0 when the owner is gone (sets HS_WHY to dead or pid-reuse), 1 when it
# is (or may be) alive, 2 when the line is malformed (ownerless). Pure read.
_heavy_is_stale() {
    HS_WHY=""
    _heavy_parse "$1" || return 2
    if ! _heavy_pid_alive "$HO_PID"; then
        HS_WHY=dead
        return 0
    fi
    local now; now=$(mother_proc_start "$HO_PID")
    if [ -n "$now" ] && [ "$HO_LSTART" != "-" ] && [ "$now" != "$HO_LSTART" ]; then
        HS_WHY="pid-reuse"
        return 0
    fi
    return 1
}

# _heavy_log <event> <pool> <class> <pid> <job> <label> [extra...] — best effort. Before an `acquired`,
# `timeout` or `unslotted` line a log over 256 KB is moved to log.1 (one generation; a `released` or
# `reclaimed` line may overshoot by a line, saving a `wc` per release).
_heavy_log() {
    local log size ev="$1" pool="$2" class="$3" pid="$4" job="$5" label="$6"
    shift 6
    _heavy_root
    log="$_HEAVY_ROOT_DIR/log"
    [ -d "$_HEAVY_ROOT_DIR" ] || return 0
    if [ -f "$log" ]; then
        case "$ev" in
            released|reclaimed) ;;
            *)  size=$(wc -c <"$log" 2>/dev/null)
                size="${size// /}"
                [ "$(_heavy_int "$size" 0)" -le "$_HEAVY_LOG_MAX" ] || mv -f "$log" "$log.1" 2>/dev/null ;;
        esac
    fi
    # HEAVY_LOG_TS: a timestamp the caller already has (saves a `date` on the uncontended path); used once.
    printf '%s %s pool=%s class=%s pid=%s job=%s label=%s%s\n' "${HEAVY_LOG_TS:-$(date -u '+%Y-%m-%dT%H:%M:%SZ')}" \
        "$ev" "$pool" "$class" "$pid" "$job" "$label" "${*:+ $*}" >>"$log" 2>/dev/null
    HEAVY_LOG_TS=""
    return 0
}

# _heavy_excl_write <file> <text> — create <file> holding <text>, only if it does not exist yet (O_EXCL via
# bash's noclobber, a builtin; no fork). `mkdir` alone is not exclusive: uutils coreutils (GitHub's
# ubuntu-latest) reports success to BOTH of two racing `mkdir`s of one path, so after a mkdir this create
# is what decides who owns a slot or the mutex. 1 when the file exists or cannot be written.
_heavy_excl_write() {
    local rc=0
    case $- in
        *C*) printf '%s' "$2" >"$1" 2>/dev/null || rc=1 ;;
        *)   set -C; printf '%s' "$2" >"$1" 2>/dev/null || rc=1; set +C ;;
    esac
    return "$rc"
}

# _heavy_rmslot <dir> — remove a slot/mutex dir holding (at most) its owner file. Never recursive.
_heavy_rmslot() {
    rm -f "$1/owner" 2>/dev/null
    rmdir "$1" 2>/dev/null
}

# _heavy_mutex_take <pool-dir> — take <pool-dir>/.reclaim. Tries for about 2 s; a mutex whose owner is
# dead/reused is removed and retried, and one with no owner is removed once it has been ownerless for the
# grace period (the attempt is extended to cover that, so an ownerless mutex left by a SIGKILLed taker
# cannot block the pool for good). 1 on failure.
_heavy_mutex_take() {
    local m="$1/.reclaim" line rc seen="" grace now start deadline
    grace=$(_heavy_int "${MOTHER_HEAVY_OWNERLESS_GRACE_S:-}" 5)
    start=$(date +%s)
    deadline=$((start + 2))
    while :; do
        if mkdir "$m" 2>/dev/null; then
            _heavy_excl_write "$m/owner" "$(_heavy_owner_line reclaim -)" && return 0
            # An owner already there: we lost a racing mkdir (see _heavy_excl_write); the mutex is busy.
            # None: we cannot write it. rmdir only, so a co-winner's owner is never deleted.
            [ -e "$m/owner" ] || { rmdir "$m" 2>/dev/null; return 1; }
        fi
        [ -d "$m" ] || return 1
        line=$(_heavy_read "$m/owner")
        rc=0; _heavy_is_stale "$line" || rc=$?
        now=$(date +%s)
        if [ "$rc" -eq 0 ]; then
            _heavy_rmslot "$m" || return 1
            seen=""
            continue
        elif [ "$rc" -eq 2 ]; then
            if [ -z "$seen" ]; then
                seen=$now
                deadline=$((now + grace + 1))
            elif [ $((now - seen)) -ge "$grace" ]; then
                _heavy_rmslot "$m" || return 1
                seen=""
                continue
            fi
        else
            seen=""
        fi
        [ "$now" -lt "$deadline" ] || return 1
        sleep 0.05
    done
}

_heavy_mutex_drop() {
    local m="$1/.reclaim"
    _heavy_parse "$(_heavy_read "$m/owner")" && [ "$HO_PID" = "$$" ] && _heavy_rmslot "$m"
    return 0
}

# _heavy_reclaim <pool> <slot-dir> <why> — remove a stale slot under the pool mutex. <why> is dead,
# pid-reuse (the owner must still be stale on re-read) or ownerless (it must still have no owner).
# Logs one `reclaimed` line. 0 removed; 1 not removed (no longer stale, or the mutex is busy); 2 the dir
# could not be removed (a stray file, another user's dir): the tree is unusable, and HS_REASON says why.
_heavy_reclaim() {
    local pool="$1" slot="$2" why="$3" pdir line rc=0 ok=1 rmrc=0
    pdir="${slot%/*}"
    _heavy_mutex_take "$pdir" || return 1
    if [ -d "$slot" ]; then
        line=$(_heavy_read "$slot/owner")
        _heavy_is_stale "$line" || rc=$?
        if [ "$why" = ownerless ]; then
            [ "$rc" -eq 2 ] && ok=0
        elif [ "$rc" -eq 0 ]; then
            why="$HS_WHY"; ok=0
        fi
        # The removal's own status, taken under the mutex. The dir existing afterwards proves nothing:
        # acquirers do not take the mutex, so a newcomer may already have created the freed slot.
        [ "$ok" -eq 0 ] && { _heavy_rmslot "$slot" || rmrc=$?; }
    fi
    _heavy_mutex_drop "$pdir"
    [ "$ok" -eq 0 ] || return 1
    if [ "$rmrc" -ne 0 ]; then
        # shellcheck disable=SC2034  # read by the helper
        HS_REASON="cannot remove stale $slot"
        return 2
    fi
    _heavy_parse "$line" || { HO_PID=- HO_CLASS=- HO_JOB=- HO_LABEL=-; }
    _heavy_log reclaimed "$pool" "${HO_CLASS:--}" "${HO_PID:--}" "${HO_JOB:--}" "${HO_LABEL:--}" \
        "slot=${slot##*/}" "why=$why"
    return 0
}

# _heavy_ownerless_due <pool> <i> — tracks, per waiter process, when slot <i> was first seen ownerless;
# 0 once that is at least the grace period ago. _heavy_ownerless_clear <pool> <i> forgets it.
_heavy_ownerless_due() {
    local var="_HS_SEEN_${1}_$2" seen now grace
    eval "seen=\${$var:-}"
    now=$(date +%s)
    if [ -z "$seen" ]; then
        eval "$var=$now"
        seen=$now
    fi
    grace=$(_heavy_int "${MOTHER_HEAVY_OWNERLESS_GRACE_S:-}" 5)
    [ $((now - seen)) -ge "$grace" ]
}
_heavy_ownerless_clear() { eval "_HS_SEEN_${1}_$2="; }

# _heavy_scan_one <pool> <slot-dir> <i> — reclaim the slot if stale; 0 when it is (still) occupied.
# Sets HS_UNUSABLE when a stale slot could not be removed.
_heavy_scan_one() {
    local pool="$1" slot="$2" i="$3" line rc rrc
    line=$(_heavy_read "$slot/owner")
    rc=0; _heavy_is_stale "$line" || rc=$?
    if [ "$rc" -eq 0 ]; then
        _heavy_ownerless_clear "$pool" "$i"
        rrc=0; _heavy_reclaim "$pool" "$slot" "$HS_WHY" || rrc=$?
    elif [ "$rc" -eq 2 ]; then
        rrc=1
        _heavy_ownerless_due "$pool" "$i" && { rrc=0; _heavy_reclaim "$pool" "$slot" ownerless || rrc=$?; }
        [ "$rrc" -eq 0 ] && _heavy_ownerless_clear "$pool" "$i"
    else
        _heavy_ownerless_clear "$pool" "$i"
        return 0
    fi
    [ "$rrc" -eq 2 ] && HS_UNUSABLE="$HS_REASON"
    [ "$rrc" -ne 0 ]
}

# _heavy_scan <pool> <limit> — reclaim stale slots, then set HS_LIVE (occupied slots of any index,
# ownerless-in-grace included: holders above a lowered limit keep counting until they finish, so the
# new limit holds) and HS_HOLDERS (one "epoch<TAB>who" line per slot, for the wait messages).
# HS_UNUSABLE is set (non-empty) when a stale slot cannot be removed.
_heavy_scan() {
    local pool="$1" limit="$2" pdir slot i who rc
    _heavy_root
    pdir="$_HEAVY_ROOT_DIR/$pool"
    # shellcheck disable=SC2034  # HS_UNUSABLE is read by the helper
    HS_LIVE=0 HS_HOLDERS="" HS_UNUSABLE=""
    i=1
    while [ "$i" -le "$limit" ]; do
        slot="$pdir/slot-$i"
        if [ -d "$slot" ]; then
            _heavy_scan_one "$pool" "$slot" "$i" && HS_LIVE=$((HS_LIVE + 1))
        else
            _heavy_ownerless_clear "$pool" "$i"
        fi
        i=$((i + 1))
    done
    for slot in "$pdir"/slot-*; do
        [ -d "$slot" ] || continue
        i="${slot##*slot-}"
        case "$i" in ''|*[!0-9]*) continue ;; esac
        if [ "$i" -gt "$limit" ]; then
            # Above the limit: a dead/reused owner is reclaimed, and so is an ownerless dir once it has
            # been ownerless for the grace period (same rule as within the limit; a SIGKILL between
            # _heavy_rmslot's two removals would otherwise leave the pool full forever). A live owner
            # keeps counting.
            rc=0; _heavy_is_stale "$(_heavy_read "$slot/owner")" || rc=$?
            if [ "$rc" -eq 0 ]; then
                _heavy_ownerless_clear "$pool" "$i"
                _heavy_reclaim "$pool" "$slot" "$HS_WHY" && continue
            elif [ "$rc" -eq 2 ]; then
                _heavy_ownerless_due "$pool" "$i" && { _heavy_reclaim "$pool" "$slot" ownerless && { _heavy_ownerless_clear "$pool" "$i"; continue; }; }
            else
                _heavy_ownerless_clear "$pool" "$i"
            fi
            [ -d "$slot" ] && HS_LIVE=$((HS_LIVE + 1))
        fi
        [ -d "$slot" ] || continue
        if _heavy_parse "$(_heavy_read "$slot/owner")"; then
            # The job id when the holder has one, else its label.
            who="$HO_LABEL"
            [ -n "$HO_JOB" ] && [ "$HO_JOB" != "-" ] && who="$HO_JOB"
            HS_HOLDERS="${HS_HOLDERS}${HO_EPOCH}"$'\t'"$who"$'\n'
        else
            HS_HOLDERS="${HS_HOLDERS}9999999999"$'\t'"(starting)"$'\n'
        fi
    done
}

# _heavy_holders_text <now> — "a for 93s" (one holder) or "a (93s), b (12s)", oldest first.
_heavy_holders_text() {
    local now="$1"
    [ -n "$HS_HOLDERS" ] || { printf 'nobody (queue ahead)'; return 0; }
    printf '%s' "$HS_HOLDERS" | sort -n | awk -F'\t' -v now="$now" '
        NF >= 2 { n++; who[n] = $2; age[n] = now - $1; if (age[n] < 0) age[n] = 0 }
        END {
            if (n == 1) { printf "%s for %ds", who[1], age[1]; exit }
            for (i = 1; i <= n; i++) printf "%s%s (%ds)", (i > 1 ? ", " : ""), who[i], age[i]
        }'
}

# _heavy_try_acquire <pool> <limit> <owner-line> — mkdir the lowest free slot-<i>, i <= limit, and write
# its owner. Sets HS_SLOT (the slot dir). 0 acquired, 1 none free, 2 the tree is unusable (fail open).
# shellcheck disable=SC2034  # HS_SLOT / HS_REASON are outputs read by the caller
_heavy_try_acquire() {
    local pool="$1" limit="$2" line="$3" pdir i=1 slot mrc
    _heavy_root
    pdir="$_HEAVY_ROOT_DIR/$pool"
    HS_SLOT=""
    while [ "$i" -le "$limit" ]; do
        slot="$pdir/slot-$i"
        mrc=0; _heavy_mkslot "$pdir" "$slot" || mrc=$?
        if [ "$mrc" -eq 0 ]; then
            if _heavy_excl_write "$slot/owner" "$line"; then
                HS_SLOT="$slot"
                return 0
            fi
            if [ -e "$slot/owner" ]; then
                # Another acquirer's mkdir "succeeded" too and its owner landed first: the slot is held.
                i=$((i + 1))
                continue
            fi
            # Reclaimed out from under us (dir gone): try again later. Otherwise the disk is the problem
            # (rmdir only: never delete an owner a co-winner may be writing).
            [ -d "$slot" ] || return 1
            rmdir "$slot" 2>/dev/null
            HS_REASON="cannot write $slot/owner"
            return 2
        fi
        if [ "$mrc" -eq 2 ]; then
            HS_REASON="cannot create $slot"
            return 2
        fi
        i=$((i + 1))
    done
    return 1
}

# _heavy_mkslot <pool-dir> <slot-dir> — 0 created, 1 held by someone else, 2 cannot be created. A failed
# mkdir with the dir gone afterwards is usually a holder releasing in between, so it is tried once more;
# only a pool dir that is not writable, or a second failure with the dir still absent, is a real fault.
_heavy_mkslot() {
    mkdir "$2" 2>/dev/null && return 0
    [ -d "$2" ] && return 1
    [ -w "$1" ] || return 2
    mkdir "$2" 2>/dev/null && return 0
    [ -d "$2" ] && return 1
    return 2
}

# _heavy_release <slot-dir> — remove our own slot (only if its owner is still this process).
_heavy_release() {
    [ -n "${1:-}" ] && [ -d "$1" ] || return 0
    _heavy_parse "$(_heavy_read "$1/owner")" && [ "$HO_PID" = "$$" ] && _heavy_rmslot "$1"
    return 0
}

# _heavy_tickets <pool> — prune stale tickets (dead or reused pid), print the live ones in serving order.
_heavy_tickets() {
    local wdir t name pid line rc
    _heavy_root
    wdir="$_HEAVY_ROOT_DIR/$1/waiters"
    [ -d "$wdir" ] || return 0
    # Glob order is the serving order (the helper runs under LC_ALL=C).
    for t in "$wdir"/*; do
        [ -f "$t" ] || continue
        name="${t##*/}"
        pid="${name#*-}"
        case "$pid" in ''|*[!0-9]*) continue ;; esac
        if ! _heavy_pid_alive "$pid"; then
            rm -f "$t"
            continue
        fi
        line=$(_heavy_read "$t")
        rc=0; _heavy_is_stale "$line" || rc=$?
        # Stale owner, or a malformed/empty ticket that has sat past the grace period (a writer that
        # died mid-write would otherwise block the queue for as long as its pid lives or is reused).
        if [ "$rc" -eq 0 ] || { [ "$rc" -eq 2 ] && _heavy_ownerless_old "$t"; }; then
            rm -f "$t"
            continue
        fi
        printf '%s\n' "$name"
    done
}

# _heavy_stale_slots_prune / mother_heavy_prune — remove ONLY stale slots and tickets in every pool;
# prints one line per removal. A live holder, and a slot that is still being created, are left alone.
mother_heavy_prune() {
    local root pool slot t line n=0 name pid why opid rrc
    _heavy_root
    root="$_HEAVY_ROOT_DIR"
    for pool in $_HEAVY_POOLS; do
        [ -d "$root/$pool" ] || continue
        for slot in "$root/$pool"/slot-*; do
            [ -d "$slot" ] || continue
            line=$(_heavy_read "$slot/owner")
            rrc=0; _heavy_is_stale "$line" || rrc=$?
            if [ "$rrc" -eq 2 ]; then
                # No owner: being created (a waiter reclaims it after the grace period), unless it holds
                # other files, which no reclaim can remove; say so rather than "nothing stale".
                local extra=""
                extra=$(cd "$slot" 2>/dev/null && for f in * .[!.]*; do [ -e "$f" ] && [ "$f" != owner ] && printf '%s ' "$f"; done)
                if [ -n "$extra" ]; then
                    echo "could not remove stale slot $pool/${slot##*/} (no owner): it holds other files: ${extra% }; remove them by hand"
                elif _heavy_ownerless_old "$slot"; then
                    rrc=0; _heavy_reclaim "$pool" "$slot" ownerless || rrc=$?
                    case "$rrc" in
                        0) echo "removed stale slot $pool/${slot##*/} (no owner)"; n=$((n + 1)) ;;
                        2) echo "could not remove stale slot $pool/${slot##*/} (no owner): $HS_REASON" ;;
                        *) echo "left slot $pool/${slot##*/} (no owner): the reclaim lock is busy; try again" ;;
                    esac
                fi
                continue
            fi
            [ "$rrc" -eq 0 ] || continue
            why="$HS_WHY" opid="$HO_PID"
            rrc=0; _heavy_reclaim "$pool" "$slot" "$why" || rrc=$?
            case "$rrc" in
                0) echo "removed stale slot $pool/${slot##*/} (pid $opid, $why)"; n=$((n + 1)) ;;
                2) echo "could not remove stale slot $pool/${slot##*/} (pid $opid, $why): $HS_REASON" ;;
                *) echo "left slot $pool/${slot##*/} (pid $opid): no longer stale, or the reclaim lock is busy; try again" ;;
            esac
        done
        for t in "$root/$pool"/waiters/*; do
            [ -f "$t" ] || continue
            name="${t##*/}"; pid="${name#*-}"
            line=$(_heavy_read "$t")
            rrc=0; _heavy_is_stale "$line" || rrc=$?
            if { case "$pid" in ''|*[!0-9]*) false ;; *) ! _heavy_pid_alive "$pid" ;; esac; } \
                || [ "$rrc" -eq 0 ] || { [ "$rrc" -eq 2 ] && _heavy_ownerless_old "$t"; }; then
                rm -f "$t" && { echo "removed stale ticket $pool/waiters/$name"; n=$((n + 1)); }
            fi
        done
    done
    [ "$n" -gt 0 ] || echo "nothing stale"
    return 0
}

# _heavy_ownerless_old <slot-dir> — 0 when the dir's mtime is at least the ownerless grace period ago (by
# the file clock, so a one-shot caller like prune/doctor needs no memory of earlier sightings).
_heavy_ownerless_old() {
    local m grace
    # GNU stat first: on GNU `stat -f` is filesystem status and prints junk.
    m=$(stat -c %Y "$1" 2>/dev/null) || m=$(stat -f %m "$1" 2>/dev/null) || m=0
    case "$m" in ''|*[!0-9]*) m=0 ;; esac
    grace=$(_heavy_int "${MOTHER_HEAVY_OWNERLESS_GRACE_S:-}" 5)
    [ "$m" -gt 0 ] && [ $(( $(date +%s) - m )) -ge "$grace" ]
}

# _heavy_rows <now> — one TSV row per holder (H) and waiter (W) of every pool. Pure read.
_heavy_rows() {
    local now="$1" root pool slot t line stale name
    _heavy_root
    root="$_HEAVY_ROOT_DIR"
    for pool in $_HEAVY_POOLS; do
        [ -d "$root/$pool" ] || continue
        for slot in "$root/$pool"/slot-*; do
            [ -d "$slot" ] || continue
            line=$(_heavy_read "$slot/owner")
            stale=false
            _heavy_is_stale "$line" && stale=true
            if _heavy_parse "$line"; then
                printf 'H\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$pool" "${slot##*slot-}" "$HO_PID" "$HO_CLASS" \
                    "$HO_JOB" "$HO_LABEL" "$((now - HO_EPOCH))" "$stale"
            else
                stale=false
                _heavy_ownerless_old "$slot" && stale=true
                printf 'H\t%s\t%s\t-\t-\t-\t(being created)\t0\t%s\n' "$pool" "${slot##*slot-}" "$stale"
            fi
        done
        for t in "$root/$pool"/waiters/*; do
            [ -f "$t" ] || continue
            name="${t##*/}"
            if _heavy_parse "$(_heavy_read "$t")"; then
                stale=false
                _heavy_is_stale "$(_heavy_read "$t")" && stale=true
                printf 'W\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$pool" "$HO_PID" "$HO_CLASS" "$HO_JOB" "$HO_LABEL" \
                    "$((now - HO_EPOCH))" "$stale"
            else
                printf 'W\t%s\t%s\t-\t-\t-\t0\ttrue\n' "$pool" "${name#*-}"
            fi
        done
    done
}

# mother_heavy_slots_json [<now>] — the `heavy_slots` object of `mother status --format json`. Pure read.
mother_heavy_slots_json() {
    local now="${1:-}" root writable=false
    now=$(_heavy_int "$now" "$(date +%s)")
    _heavy_root
    root="$_HEAVY_ROOT_DIR"
    if [ -d "$root" ]; then
        [ -w "$root" ] && writable=true
    else
        local p; p=$(dirname "$root")
        while [ ! -d "$p" ] && [ "$p" != / ]; do p=$(dirname "$p"); done
        [ -w "$p" ] && writable=true
    fi
    _heavy_rows "$now" | jq -Rsc --arg dir "$root" --argjson w "$writable" \
        --argjson lx "$(mother_heavy_limit xcode quiet)" --argjson lr "$(mother_heavy_limit rust quiet)" \
        --argjson lh "$(mother_heavy_limit heavy quiet)" '
        def num: if . == "-" then null else (tonumber? // null) end;
        def job: if . == "-" then null else . end;
        [split("\n")[] | select(length > 0) | split("\t")] as $rows
        | def pool($p; $limit; $classes):
            {limit: $limit, classes: $classes,
             holders: [$rows[] | select(.[0] == "H" and .[1] == $p)
                       | {slot: (.[2] | num), pid: (.[3] | num), class: (.[4] | job), job_id: (.[5] | job),
                          label: .[6], age_s: (.[7] | num), stale: (.[8] == "true")}],
             waiters: [$rows[] | select(.[0] == "W" and .[1] == $p)
                       | {pid: (.[2] | num), class: (.[3] | job), job_id: (.[4] | job), label: .[5],
                          waited_s: (.[6] | num), stale: (.[7] == "true")}]};
        {pools: {xcode: pool("xcode"; $lx; ["xcode", "swift"]), rust: pool("rust"; $lr; ["rust"]),
                 heavy: pool("heavy"; $lh; ["heavy"])},
         dir: $dir, writable: $w}'
}

# mother_heavy_slots_text [<now>] [--full] — the one-line `heavy slots:` summary of `mother status`, or
# (--full) the table of `mother doctor` / `mother heavy status`. Pure read.
mother_heavy_slots_text() {
    local now="" full=0 a json
    for a in "$@"; do
        case "$a" in --full) full=1 ;; *) now="$a" ;; esac
    done
    json=$(mother_heavy_slots_json "$now") || return 0
    printf '%s' "$json" | jq -r --argjson full "$full" '
        def dur: if . == null then "?" elif . >= 3600 then "\(. / 3600 | floor)h\((. % 3600 / 60 | floor) | tostring | if length < 2 then "0" + . else . end)m"
                 else "\(. / 60 | floor)m\((. % 60) | tostring | if length < 2 then "0" + . else . end)s" end;
        def who: if .job_id then "job \(.job_id)" else .label end;
        def held: [.holders[] | select(.stale | not)];
        def lim: if .limit == 0 then "unlimited" else (.limit | tostring) end;
        if $full == 0 then
            "heavy slots: " + ([.pools | to_entries[] | .key as $p | .value
                | if .limit == 0 and (held | length) == 0 then "\($p) unlimited"
                  else "\($p) \(held | length)/\(lim)"
                    + ([(held[] | "\(if .job_id then "job \(.job_id), " else "" end)\(.label), \(.age_s | dur)"),
                        (if (.waiters | length) > 0 then "\(.waiters | length) waiting" else empty end),
                        ([.holders[] | select(.stale)] | if length > 0 then "\(length) stale" else empty end)]
                       | if length > 0 then " (" + join("; ") + ")" else "" end)
                  end] | join(", "))
        else
            "heavy slots (\(.dir)):",
            (.pools | to_entries[] | .key as $p | .value
                | "  \($p) [\(.classes | join(", "))] limit \(lim): \(held | length) held, \(.waiters | length) waiting",
                  (.holders[] | "    slot \(.slot // "?")  \(who)  \(.class // "-")  \"\(.label)\"  pid \(.pid // "-")  \(.age_s | dur)\(if .stale then "  STALE" else "" end)"),
                  (.waiters[] | "    waiting: \(who)  \(.class // "-")  \"\(.label)\"  pid \(.pid // "-")  \(.waited_s | dur)\(if .stale then "  STALE" else "" end)")),
            "slot dir writable: \(if .writable then "yes" else "no" end)"
        end'
}
