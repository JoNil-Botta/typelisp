#!/usr/bin/env sh

# Callers select COMPILER and HOST_OS and supply ROOT. The two gates and the
# forced SDE pass share a content-addressed runner for the same compiler.
. "$ROOT/scripts/lib-bounded-pool.sh"

# The default-manifest `.res` the runner's Windows links add (written into
# directory $1), in the runner's path form; empty on Linux.
ci_gate_runner_manifest() {
    if [ "$HOST_OS" = windows ]; then
        . "$ROOT/scripts/lib-pe-resources.sh"
        mkdir -p "$1" && pe_manifest_res "$1" && ci_gate_runner_path "$1/manifest.res"
    fi
}

ci_gate_runner_path() {
    if [ "$HOST_OS" = windows ] && [ -n "$1" ]; then
        cygpath -am "$1"
    else
        printf '%s\n' "$1"
    fi
}

ci_gate_runner_tool() {
    _cgr_tool=$1
    if [ "$HOST_OS" = windows ]; then
        if [ -f "$_cgr_tool.exe" ]; then
            _cgr_tool=$_cgr_tool.exe
        fi
        ci_gate_runner_path "$_cgr_tool"
    else
        printf '%s\n' "$_cgr_tool"
    fi
}

ci_gate_runner_build() {
    _cgr_src=tools/ci-gate-runner
    _cgr_hashes=$(find -L "$_cgr_src" stdlib -type f -exec sha256sum -- {} +) || return 1
    _cgr_compiler=$(sha256sum < "$COMPILER") || return 1
    _cgr_key=$(
        { printf '%s\n' "$_cgr_compiler" "$HOST_OS" opt1; printf '%s\n' "$_cgr_hashes" | LC_ALL=C sort; } |
            sha256sum
    ) || return 1
    _cgr_cache="$ROOT/target/ci-gate-runner/$(printf '%s\n' "$_cgr_key" | cut -d ' ' -f 1)"
    CI_GATE_RUNNER=$_cgr_cache/runner
    [ "$HOST_OS" != windows ] || CI_GATE_RUNNER=$CI_GATE_RUNNER.exe
    if [ ! -x "$CI_GATE_RUNNER" ]; then
        (
            set -e
            LOCK_HELD=0
            scratch=
            trap '
                [ -z "$scratch" ] || rm -rf -- "$scratch" || :
                if [ "$LOCK_HELD" -eq 1 ]; then
                    bounded_pool_unlock "$_cgr_cache/build-lock"
                fi
            ' EXIT
            trap 'exit 1' HUP INT TERM
            # Callers check our status, which can suppress errexit.
            mkdir -p "$_cgr_cache/build-lock" || exit 1
            bounded_pool_lock "$_cgr_cache/build-lock" || exit 1
            LOCK_HELD=1
            if [ ! -x "$CI_GATE_RUNNER" ]; then
                scratch=$(mktemp -d "$_cgr_cache/.build.XXXXXX") || exit 1
                output="$scratch/$(basename -- "$CI_GATE_RUNNER")"
                "$COMPILER" build "$_cgr_src/main.tl" --stdlib-root stdlib \
                    --stdlib-root "$_cgr_src" --opt-level 1 -o "$output" >&2 || exit 1
                [ -s "$output" ] && [ -x "$output" ] || exit 1
                mv -- "$output" "$CI_GATE_RUNNER"
            fi
        ) || return 1
    fi
}
