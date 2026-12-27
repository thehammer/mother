#!/usr/bin/env bash
# test-shards.sh — deterministic sharding of the bats suite, plus the guards CI relies on.
#
# Usage:
#   test-shards.sh list                 top-level tests/*.bats basenames, sorted (every file, both platforms)
#   test-shards.sh macos                the files tagged `# requires: macos` (the macOS-only set), sorted
#   test-shards.sh linux                every other file (what the Linux shards split between them), sorted
#   test-shards.sh assign M             `shard<TAB>file<TAB>weight` for every Linux file (greedy LPT, 1-based shards)
#   test-shards.sh pick N M             Linux shard N's files (of M), heaviest first
#   test-shards.sh check M              coverage guard + quarantine/allowed-skip validation; prints the matrix
#                                       JSON ([1,..,M]) on stdout and a per-shard weight table on stderr
#   test-shards.sh weights <dir>...     merge `timings.tsv` files under the dirs into tests/shard-weights.tsv
#   test-shards.sh lanes K <file>...    split a file list into K LPT lanes: `lane<TAB>file`
#   test-shards.sh worker-list          the files in tests/worker-mode-files.txt, in file order
#   test-shards.sh worker-assign W      `shard<TAB>file<TAB>weight` for every worker-mode file (same LPT and weights)
#   test-shards.sh worker-pick N W      worker shard N's files (of W), heaviest first
#   test-shards.sh worker-check W       guard for the worker list (exists, once, not macOS, W <= files); prints
#                                       the matrix JSON ([1,..,W]) on stdout and a per-shard table on stderr
#   test-shards.sh verify-ran <dir> M W fail unless the timings under <dir> (one `bats-timings-N` subdir per Linux
#                                       shard, one `bats-worker-timings-N` per worker shard) show every Linux
#                                       file and every worker-mode file ran exactly once
#
# macOS-only tests: a bats file whose first 10 lines contain `# requires: macos` (optionally followed by
# ` - reason`) is excluded from the Linux shards and run by the single macOS CI job (`run-tests.sh --macos`).
# Every file is in exactly one set: tagged = macOS set, untagged = the Linux shards. To tag a new file, add the
# marker line under its header comment; CLAUDE.md "Tests" has the rules for when a test belongs there.
#
# Assignment: files sorted by weight desc (ties by name), each to the currently lightest shard (ties: lowest
# index). Weights come from tests/shard-weights.tsv (`file<TAB>seconds`); a file without one gets the median.
# Everything is a pure function of the files + weights, so every shard computes the same plan.
#
# Env overrides (used by tests/ci_shards.bats): MOTHER_TESTS_DIR (default plugins/mother/tests) and
# MOTHER_BROKER_DIR (default plugins/mother/broker, only read to validate `go` quarantine rows).
#
# Bash-3.2-safe (no declare -A / mapfile); awk and POSIX tools only.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd -P)"
TESTS_DIR="${MOTHER_TESTS_DIR:-$PLUGIN_DIR/tests}"
BROKER_DIR="${MOTHER_BROKER_DIR:-$PLUGIN_DIR/broker}"
WEIGHTS="$TESTS_DIR/shard-weights.tsv"
WORKER_LIST="$TESTS_DIR/worker-mode-files.txt"
QUARANTINE="$TESTS_DIR/quarantine.tsv"
ALLOWED_SKIPS="$TESTS_DIR/ci-allowed-skips.tsv"
ISSUE_RE='^https://github\.com/thehammer/mother/issues/[0-9]+$'

die() { echo "test-shards: $*" >&2; exit 1; }

_need_pos_int() { # <what> <value>
    case "$2" in
        ''|*[!0-9]*) die "$1 must be a positive integer, got '$2'" ;;
    esac
    [ "$2" -ge 1 ] || die "$1 must be >= 1, got '$2'"
}

# --- list / weights -----------------------------------------------------------------------------

cmd_list() {
    local f
    for f in "$TESTS_DIR"/*.bats; do
        [ -f "$f" ] && basename "$f"
    done | LC_ALL=C sort
}

_is_macos_only() { # <file>
    head -n 10 "$TESTS_DIR/$1" 2>/dev/null | grep -Eq '^# requires: macos([[:space:]]|$)'
}

cmd_macos() {
    local f
    for f in $(cmd_list); do _is_macos_only "$f" && echo "$f"; done
    return 0
}

cmd_linux() {
    local f
    for f in $(cmd_list); do _is_macos_only "$f" || echo "$f"; done
    return 0
}

# stdin: file names. stdout: `file<TAB>weight`, unweighted files at the median of the known weights.
_with_weights() {
    local wf="$WEIGHTS"
    [ -f "$wf" ] || wf=/dev/null
    awk -F'\t' -v wf="$wf" '
        BEGIN {
            while ((getline line < wf) > 0) {
                if (line ~ /^#/ || line ~ /^[ \t]*$/) continue
                split(line, p, "\t")
                if (p[2] != "" && p[2] ~ /^[0-9]+(\.[0-9]+)?$/) w[p[1]] = p[2] + 0
            }
        }
        { names[++n] = $1 }
        END {
            k = 0
            for (i = 1; i <= n; i++) if (names[i] in w) known[++k] = w[names[i]]
            med = 1
            if (k > 0) {
                for (i = 2; i <= k; i++) {        # insertion sort
                    v = known[i]; j = i - 1
                    while (j >= 1 && known[j] > v) { known[j + 1] = known[j]; j-- }
                    known[j + 1] = v
                }
                med = (k % 2) ? known[(k + 1) / 2] : (known[k / 2] + known[k / 2 + 1]) / 2
            }
            for (i = 1; i <= n; i++)
                printf "%s\t%g\n", names[i], (names[i] in w) ? w[names[i]] : med
        }'
}

# stdin: `file<TAB>weight`. stdout: `slot<TAB>file<TAB>weight` (greedy LPT over K slots, heaviest first).
_lpt() { # <K>
    awk -F'\t' -v K="$1" '
        { f[++n] = $1; w[n] = $2 + 0 }
        END {
            for (i = 1; i <= n; i++) idx[i] = i
            for (i = 2; i <= n; i++) {            # insertion sort: weight desc, name asc
                v = idx[i]; j = i - 1
                while (j >= 1 && (w[idx[j]] < w[v] || (w[idx[j]] == w[v] && f[idx[j]] > f[v]))) {
                    idx[j + 1] = idx[j]; j--
                }
                idx[j + 1] = v
            }
            for (s = 1; s <= K; s++) load[s] = 0
            for (i = 1; i <= n; i++) {
                x = idx[i]; best = 1
                for (s = 2; s <= K; s++) if (load[s] < load[best]) best = s
                load[best] += w[x]
                printf "%d\t%s\t%g\n", best, f[x], w[x]
            }
        }'
}

cmd_assign() {
    _need_pos_int "M" "${1:-}"
    cmd_linux | _with_weights | _lpt "$1"
}

cmd_pick() {
    _need_pos_int "N" "${1:-}"
    _need_pos_int "M" "${2:-}"
    [ "$1" -le "$2" ] || die "shard $1 is out of range for $2 shards"
    cmd_assign "$2" | awk -F'\t' -v n="$1" '$1 == n { print $2 }'
}

cmd_lanes() {
    _need_pos_int "K" "${1:-}"
    local k="$1"
    shift
    [ "$#" -gt 0 ] || return 0
    printf '%s\n' "$@" | _with_weights | _lpt "$k" | awk -F'\t' '{ print $1 "\t" $2 }'
}

cmd_weights() {
    [ "$#" -gt 0 ] || die "weights: give at least one directory holding timings.tsv files"
    local d t tmp
    tmp="$(mktemp)"
    {
        cmd_list | sed 's/^/L\t/'
        [ -f "$WEIGHTS" ] && sed 's/^/W\t/' "$WEIGHTS"
        for d in "$@"; do
            [ -d "$d" ] || die "weights: not a directory: $d"
            find "$d" -name timings.tsv | LC_ALL=C sort | while IFS= read -r t; do
                sed 's/^/T\t/' "$t"
            done
        done
    } | awk -F'\t' '
        $1 == "L" { exists[$2] = 1; next }
        $1 == "W" { if ($2 !~ /^#/ && $3 != "") old[$2] = $3 + 0; next }
        $1 == "T" { if ($2 != "" && $3 != "") cur[$2] = $3 + 0; next }
        END {
            for (f in exists) {
                if (f in cur) v = cur[f]; else if (f in old) v = old[f]; else continue
                v = int(v + 0.5); if (v < 1) v = 1
                printf "%s\t%d\n", f, v
            }
        }' | LC_ALL=C sort > "$tmp"
    {
        echo "# shard-weights.tsv — per-file seconds used by scripts/test-shards.sh to balance shards (greedy LPT)."
        echo "# Format: file<TAB>seconds. A file with no row gets the median weight, so new test files are always scheduled."
        echo "# Refresh from a CI run's timing artifacts:"
        echo "#   gh run download <run-id> -p 'bats-timings-*' -D /tmp/bats-timings"
        echo "#   plugins/mother/scripts/test-shards.sh weights /tmp/bats-timings"
        cat "$tmp"
    } > "$WEIGHTS"
    rm -f "$tmp"
    echo "test-shards: updated $WEIGHTS"
}

# --- check ----------------------------------------------------------------------------------------

_field() { printf '%s\n' "$2" | awk -F'\t' -v n="$1" '{ print $n }'; }

# <file> <test name> : does `@test "<name>"` appear in the bats file?
_bats_test_exists() {
    grep -qF -- "@test \"$2\"" "$TESTS_DIR/$1" 2>/dev/null
}

_go_test_exists() {
    local f
    for f in "$BROKER_DIR"/*_test.go; do
        [ -f "$f" ] && grep -qF -- "func $1(" "$f" && return 0
    done
    return 1
}

# Echo one error line per problem in quarantine.tsv. A missing file is an empty quarantine.
_check_quarantine() {
    [ -f "$QUARANTINE" ] || return 0
    local line target name url seen="" n=0
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        case "$line" in ''|'#'*) continue ;; esac
        target="$(_field 1 "$line")"; name="$(_field 2 "$line")"; url="$(_field 3 "$line")"
        if [ -z "$target" ] || [ -z "$name" ]; then
            echo "quarantine.tsv:$n: row needs target and test name: '$line'"; continue
        fi
        if ! printf '%s\n' "$url" | grep -Eq "$ISSUE_RE"; then
            echo "quarantine.tsv:$n: $target \"$name\": missing or invalid issue URL '$url' (want https://github.com/thehammer/mother/issues/<n>)"
        fi
        if [ "$target" = go ]; then
            _go_test_exists "$name" || echo "quarantine.tsv:$n: go test '$name' not found in $BROKER_DIR/*_test.go"
        elif [ ! -f "$TESTS_DIR/$target" ]; then
            echo "quarantine.tsv:$n: bats file '$target' does not exist"
        elif ! _bats_test_exists "$target" "$name"; then
            echo "quarantine.tsv:$n: test '$name' not found in $target"
        fi
        if printf '%s' "$seen" | grep -qxF -- "$target	$name"; then
            echo "quarantine.tsv:$n: duplicate row for $target \"$name\""
        fi
        seen="$seen$target	$name
"
    done < "$QUARANTINE"
}

_check_allowed_skips() {
    [ -f "$ALLOWED_SKIPS" ] || return 0
    local line file name reason n=0
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        case "$line" in ''|'#'*) continue ;; esac
        file="$(_field 1 "$line")"; name="$(_field 2 "$line")"; reason="$(_field 3 "$line")"
        if [ -z "$file" ] || [ -z "$name" ] || [ -z "$reason" ]; then
            echo "ci-allowed-skips.tsv:$n: row needs file, test name and reason: '$line'"; continue
        fi
        if [ ! -f "$TESTS_DIR/$file" ]; then
            echo "ci-allowed-skips.tsv:$n: bats file '$file' does not exist"
        elif ! _bats_test_exists "$file" "$name"; then
            echo "ci-allowed-skips.tsv:$n: test '$name' not found in $file"
        fi
    done < "$ALLOWED_SKIPS"
}

_check_no_subdir_tests() {
    local sub
    sub="$(find "$TESTS_DIR" -mindepth 2 -name '*.bats' | LC_ALL=C sort)"
    [ -z "$sub" ] || printf 'bats files in a subdirectory (bats and the shard lister would silently skip them):\n%s\n' "$sub"
}

# Every file is in exactly one Linux shard (untagged) or exactly the macOS set (tagged), never both, never neither.
_check_each_file_assigned_once() { # <assigned plan> <files> <macos files>
    local f c m
    for f in $2; do
        c="$(printf '%s\n' "$1" | awk -F'\t' -v f="$f" '$2 == f { n++ } END { print n + 0 }')"
        m="$(printf '%s\n' "$3" | grep -cxF -- "$f")"
        [ $((c + m)) -eq 1 ] || echo "$f is in $c Linux shards and $m macOS sets (want exactly 1 in total)"
    done
}

cmd_check() {
    _need_pos_int "M" "${1:-}"
    local m="$1" errors files assigned macos i matrix=""
    files="$(cmd_list)"
    macos="$(cmd_macos)"
    [ -n "$files" ] || die "no top-level *.bats files in $TESTS_DIR"

    assigned="$(cmd_assign "$m")"
    errors="$(_check_no_subdir_tests; _check_each_file_assigned_once "$assigned" "$files" "$macos"; _check_quarantine; _check_allowed_skips)"
    if [ -n "$errors" ]; then
        printf 'test-shards: check failed:\n%s\n' "$errors" >&2
        exit 1
    fi

    printf '%s\n' "$assigned" | awk -F'\t' -v m="$m" '
        { n[$1]++; w[$1] += $3 }
        END { for (s = 1; s <= m; s++) printf "shard %d/%d: %d files, weight %g\n", s, m, n[s], w[s] }' >&2
    echo "macOS set: $(printf '%s\n' "$macos" | grep -c .) files, weight $(printf '%s\n' "$macos" | grep . | _with_weights | awk -F'\t' '{ s += $2 } END { print s + 0 }')" >&2
    for i in $(seq 1 "$m"); do
        matrix="$matrix${matrix:+,}$i"
    done
    echo "[$matrix]"
}

# --- worker-mode shards -------------------------------------------------------------------------

cmd_worker_list() {
    [ -f "$WORKER_LIST" ] || die "missing worker list: $WORKER_LIST"
    awk '{ sub(/^[ \t]+/, ""); sub(/[ \t\r]+$/, "") } $0 != "" && $0 !~ /^#/' "$WORKER_LIST"
}

cmd_worker_assign() {
    _need_pos_int "W" "${1:-}"
    local files
    files="$(cmd_worker_list)" || exit 1
    printf '%s\n' "$files" | grep . | _with_weights | _lpt "$1"
}

cmd_worker_pick() {
    _need_pos_int "N" "${1:-}"
    _need_pos_int "W" "${2:-}"
    [ "$1" -le "$2" ] || die "shard $1 is out of range for $2 shards"
    local plan
    plan="$(cmd_worker_assign "$2")" || exit 1
    printf '%s\n' "$plan" | awk -F'\t' -v n="$1" '$1 == n { print $2 }'
}

# One error line per problem with the worker list.
_check_worker_files() { # <files> <assigned plan> <W>
    local f count=0 c
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        count=$((count + 1))
        case "$f" in
            */*) echo "worker-mode-files.txt: '$f' is not a top-level tests/*.bats file" ;;
            *.bats)
                if [ ! -f "$TESTS_DIR/$f" ]; then
                    echo "worker-mode-files.txt: '$f' does not exist"
                elif _is_macos_only "$f"; then
                    echo "worker-mode-files.txt: '$f' is tagged '# requires: macos' (worker shards run on Linux)"
                fi ;;
            *) echo "worker-mode-files.txt: '$f' is not a top-level tests/*.bats file" ;;
        esac
        c="$(printf '%s\n' "$2" | F="$f" awk -F'\t' '$2 == ENVIRON["F"] { n++ } END { print n + 0 }')"
        [ "$c" -eq 1 ] || echo "worker-mode-files.txt: '$f' is in $c worker shards (want exactly 1)"
    done <<EOF2
$1
EOF2
    printf '%s\n' "$1" | grep . | LC_ALL=C sort | uniq -d | sed "s/.*/worker-mode-files.txt: '&' is listed twice/"
    [ "$count" -gt 0 ] || echo "worker-mode-files.txt: no files listed"
    [ "$3" -le "$count" ] || echo "worker-mode-files.txt: $3 worker shards for $count files would leave a shard empty"
}

cmd_worker_check() {
    _need_pos_int "W" "${1:-}"
    local w="$1" files assigned errors i matrix=""
    files="$(cmd_worker_list)" || exit 1
    assigned="$(cmd_worker_assign "$w")" || exit 1
    errors="$(_check_worker_files "$files" "$assigned" "$w")"
    if [ -n "$errors" ]; then
        printf 'test-shards: worker-check failed:\n%s\n' "$errors" >&2
        exit 1
    fi

    printf '%s\n' "$assigned" | awk -F'\t' -v m="$w" '
        { n[$1]++; w[$1] += $3 }
        END { for (s = 1; s <= m; s++) printf "worker shard %d/%d: %d files, weight %g\n", s, m, n[s], w[s] }' >&2
    for i in $(seq 1 "$w"); do
        matrix="$matrix${matrix:+,}$i"
    done
    echo "[$matrix]"
}

# --- verify-ran ---------------------------------------------------------------------------------

# One error line per fault for one set of shards: <dir>/<prefix>-1..K, which together must hold exactly the
# <expected> files, each once.
_verify_shard_set() { # <dir> <prefix> <K> <expected files> <set name>
    local dir="$1" prefix="$2" k="$3" i d n ran=""
    for i in $(seq 1 "$k"); do
        if [ -f "$dir/$prefix-$i/timings.tsv" ]; then
            ran="$ran$(cut -f1 "$dir/$prefix-$i/timings.tsv")
"
        else
            echo "$5 shard timings missing: $prefix-$i/timings.tsv"
        fi
    done
    for d in "$dir/$prefix"-*; do
        [ -e "$d" ] || continue
        n="${d##*/"$prefix"-}"
        case "$n" in
            ''|0*|*[!0-9]*) echo "unexpected $5 shard directory: ${d##*/}" ;;
            *) [ "$n" -le "$k" ] || echo "unexpected $5 shard directory: ${d##*/} (expected $k shards)" ;;
        esac
    done
    [ -n "$4" ] || { echo "no $5 files are assigned"; return 0; }
    { printf '%s\n' "$4" | sed 's/^/E\t/'; printf '%s' "$ran" | sed 's/^/R\t/'; } | awk -F'\t' -v set="$5" '
        $2 == "" { next }
        $1 == "E" { want[$2] = 1; next }
        { got[$2]++ }
        END {
            for (f in want) if (!(f in got)) print set " file did not run: " f
            for (f in got) {
                if (!(f in want)) print set " shards ran a file that is not assigned to them: " f
                else if (got[f] > 1) print set " file ran " got[f] " times: " f
            }
        }' | LC_ALL=C sort
}

# Anything in the timings dir that belongs to neither shard set (a flattened artifact, say).
# A function, not inline in $( ): bash 3.2 ends a command substitution at a `case` pattern's `)`.
_check_stray_entries() { # <dir>
    local d
    for d in "$1"/*; do
        [ -e "$d" ] || continue
        case "${d##*/}" in
            bats-timings-*|bats-worker-timings-*) ;;
            *) echo "unexpected entry in the timings dir: ${d##*/}" ;;
        esac
    done
}

cmd_verify_ran() {
    local dir="${1:-}" m="${2:-}" w="${3:-}" linux worker errors
    _need_pos_int "M" "$m"
    _need_pos_int "W" "$w"
    [ -d "$dir" ] || die "verify-ran: not a directory: '$dir'"
    linux="$(cmd_linux)"
    worker="$(cmd_worker_list)" || exit 1
    errors="$(
        _verify_shard_set "$dir" bats-timings "$m" "$linux" Linux
        _verify_shard_set "$dir" bats-worker-timings "$w" "$worker" worker
        _check_stray_entries "$dir"
    )"
    if [ -n "$errors" ]; then
        printf '%s\n' "$errors" >&2
        exit 1
    fi
    echo "test-shards: every assigned file ran exactly once ($m Linux shards, $w worker shards)"
}

usage() { sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

case "${1:-}" in
    list)    shift; cmd_list "$@" ;;
    macos)   shift; cmd_macos "$@" ;;
    linux)   shift; cmd_linux "$@" ;;
    assign)  shift; cmd_assign "$@" ;;
    pick)    shift; cmd_pick "$@" ;;
    check)   shift; cmd_check "$@" ;;
    weights) shift; cmd_weights "$@" ;;
    lanes)   shift; cmd_lanes "$@" ;;
    worker-list)   shift; cmd_worker_list "$@" ;;
    worker-assign) shift; cmd_worker_assign "$@" ;;
    worker-pick)   shift; cmd_worker_pick "$@" ;;
    worker-check)  shift; cmd_worker_check "$@" ;;
    verify-ran)    shift; cmd_verify_ran "$@" ;;
    -h|--help|help) usage ;;
    *) usage >&2; exit 2 ;;
esac
