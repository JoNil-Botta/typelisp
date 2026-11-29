#!/usr/bin/env sh
set -eu

# Exercise the native SPMD and safety entry/link guard in its two call modes.
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/scripts/lib-ci-timing.sh"

[ "$#" -eq 4 ]
runner=$1
work=$2
caller=$3
watchdog=$4
mkdir -p "$work"
cat > "$work/as" <<'EOF'
#!/usr/bin/env sh
printf 'assemble\n' >> "$NATIVE_ENTRY_TRACE"
EOF
cat > "$work/ld" <<'EOF'
#!/usr/bin/env sh
while [ "$#" -gt 0 ] && [ "$1" != -e ]; do shift; done
[ "$#" -eq 2 ] || exit 24
printf 'link:%s\n' "$2" >> "$NATIVE_ENTRY_TRACE"
[ "$NATIVE_ENTRY_CONTROL" != link-error ] || exit 29
EOF
chmod +x "$work/as" "$work/ld"
for TYPELISP_CI_TIMING in 0 1; do
    export TYPELISP_CI_TIMING
    for control in modern legacy fallback missing-input directory-input dangling-input link-error; do
        dir="$work/$control-$TYPELISP_CI_TIMING"
        mkdir -p "$dir"
        asm="$dir/input.s"
        trace="$dir/trace"
        expected="$dir/expected"
        : > "$trace"
        printf 'assemble\n' > "$expected"
        want=0
        entry=_tl_start
        case "$control" in
            modern) printf '_tl_start:\n' > "$asm" ;;
            legacy) printf '_start:\n' > "$asm"; entry=_start ;;
            fallback | link-error) : > "$asm" ;;
            missing-input) want=1 ;;
            directory-input) mkdir "$asm"; want=1 ;;
            dangling-input) ln -s absent "$asm"; want=1 ;;
        esac
        case "$control" in
            missing-input | directory-input | dangling-input) ;;
            *) printf 'link:%s\n' "$entry" >> "$expected" ;;
        esac
        [ "$control" != link-error ] || want=1
        ci_timing_init "$dir/timing.tsv" linux
        status=0
        NATIVE_ENTRY_TRACE="$trace" NATIVE_ENTRY_CONTROL="$control" \
            ci_timing_run "$caller-$control" entry-probe "$runner" entry-probe \
                "$dir/input" "$work/as" "$work/ld" "$caller" "$watchdog" \
                > "$dir/stdout" 2> "$dir/stderr" || status=$?
        if [ "$status" -ne "$want" ] || ! cmp "$trace" "$expected"; then
            cat "$dir/stderr" >&2
            echo "FAIL: $caller native entry control $control (expected $want, got $status)" >&2
            exit 1
        fi
        if [ "$TYPELISP_CI_TIMING" -eq 1 ]; then
            awk -F '\t' -v key="$caller-$control" -v status="$want" '
                NR == 2 && $2 == key && $3 == "entry-probe" && $5 == status {ok=1}
                END {exit !ok || NR != 2}
            ' "$dir/timing.tsv"
        else
            [ ! -e "$dir/timing.tsv" ]
        fi
    done
done
echo "Linux native entry caller self-test passed ($caller, 14 status/trace/timing controls)"
