#!/usr/bin/env sh
set -eu

[ "$#" -eq 0 ] || { echo "usage: $0" >&2; exit 2; }
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler

mkdir -p target/exp/public-language-surface
work=$(mktemp -d "$ROOT/target/exp/public-language-surface/fixtures.XXXXXX")
mkdir -p "$work/embedded"
unset TYPELISP_STDLIB_ROOT

run_route() {
    case "$route" in
        source) "$COMPILER" "$@" --stdlib-root "$ROOT/stdlib" --no-prebuilt-stdlib ;;
        embedded) (cd "$work/embedded" && "$COMPILER" "$@" --no-prebuilt-stdlib) ;;
    esac
}

reject() {
    status=0
    run_route check "$ROOT/$1" --target "$target" > "$work/rejected.log" 2>&1 || status=$?
    if [ "$status" -ne 1 ] || ! tr -d '\r' < "$work/rejected.log" | grep -Fx "$2" >/dev/null; then
        cat "$work/rejected.log" >&2
        echo "$target $route: $1 did not reject with $2" >&2
        exit 1
    fi
}

set -- tests/integration/private_intrinsic_provenance.tl \
    tests/integration/generated_string_vector_private_intrinsics.tl \
    tests/integration/comptime_current_module.tl \
    tests/spmd/stdlib_math_sqrt.tl \
    tests/safety/entry_value_scope_u2_nested_reflected_expr_string_ok.tl \
    tests/safety/raw_pointer_values_defined.tl
for fixture in "$@" "$1"; do
    if command -v cygpath >/dev/null 2>&1; then
        cygpath -m "$ROOT/$fixture"
    else
        printf '%s\n' "$ROOT/$fixture"
    fi
done > "$work/jobs.txt"
jobs=$(($# + 1))

for target in linux-x86_64 windows-x86_64; do
    for route in source embedded; do
        # Check cold jobs individually, then in one process with the first
        # fixture repeated after unrelated CTFE, SPMD and raw-pointer jobs.
        for fixture do
            run_route check "$ROOT/$fixture" --target "$target" > "$work/cold.log" 2>&1 || {
                cat "$work/cold.log" >&2
                echo "$target $route: $fixture failed its cold check" >&2
                exit 1
            }
        done
        if ! run_route check --batch "$work/jobs.txt" --target "$target" > "$work/batch.log" 2>&1 ||
            ! awk -F '|' -v jobs="$jobs" '
                { sub(/\r$/, "") }
                $1 == "CHECK_BATCH_ENTRY" {
                    if ($2 != entries || $3 != 0) exit 1
                    entries++
                }
                $1 == "CHECK_BATCH_END" {
                    if ($2 != jobs || entries != jobs) exit 1
                    ended++
                }
                END { if (ended != 1) exit 1 }
            ' "$work/batch.log"; then
            cat "$work/batch.log" >&2
            echo "$target $route: a reused checker job failed" >&2
            exit 1
        fi

        # The public equality macro generates a module containing a private
        # fallback. Keep its positive control alongside the provenance checks.
        run_route test --check "$ROOT/tests/inline/stdlib_eq.tl" --target "$target"
        reject tests/safety/macro_unsafe_hygiene_repro_reject.tl \
            'error[E0209]: typecheck: ptr-read requires unsafe context'
        reject tests/safety/unsafe_callable_value_launder_reject.tl \
            'error[E0219]: typecheck: danger is an unsafe callable and cannot be used as a plain function value; call it directly inside unsafe'
        echo "public-language-surface: $target $route provenance and safety fixtures passed"
    done
done
