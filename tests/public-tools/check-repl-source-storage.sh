#!/bin/sh
# Exercise both source buffers through the public REPL. The final expression
# reads the REPL parent's peak RSS, including allocations before cancellation.
set -eu
cd "$(dirname "$0")/../.."
compiler=${TYPELISP_BIN:-target/bootstrap-fixpoint/stage2}
root=target/exp/repl-source-storage
mkdir -p "$root"
work=$(mktemp -d "$root/run.XXXXXX")
trap 'rm -rf "$work"' EXIT
awk 'BEGIN { printf ";%08190d\n", 0 }' > "$work/chunk.tl"
for buffer in pending accepted; do
    {
        echo '(define kept : i64 42)'
        case "$buffer" in
            pending)
                echo '('
                awk 'BEGIN { for (i=0; i<800; i++) printf ";%01022d\n", 0 }'
                echo
                ;;
            accepted)
                awk -v file="$work/chunk.tl" 'BEGIN { for (i=0; i<300; i++) print ".load " file }'
                ;;
        esac
        echo '.load tests/public-tools/repl/parent-rss.linux.tl'
        echo '(and (= kept 42) (repl-rss-bounded?))'
        echo '.exit'
    } > "$work/input"
    "$compiler" repl < "$work/input" > "$work/out" 2> "$work/err"
    test ! -s "$work/err"
    grep -q 'tl> true$' "$work/out" || { echo "$buffer source exceeded the RSS bound or lost kept" >&2; exit 1; }
done
