#!/usr/bin/env sh
set -eu

# detect-simd-isa.sh - print the host CPU's runnable SIMD ISAs, one token per
# line (`sse2`, `avx2`, AVX-512 extension tokens, and aggregate `avx512` for the
# compiler backend's F+BW+DQ contract). A token is printed only when the host
# can actually EXECUTE that ISA (CPUID feature bit AND OS XSAVE state
# enablement), not merely compile for it.
#
# This lets test harnesses gate SIMD *execution* on real capability instead of
# host OS: the fleet's Windows box has AVX-512, while a generic
# `windows-latest` runner may not, so host-OS gating is wrong either way.
#
# Reusable shared helper:
#   ISAS=$(sh scripts/detect-simd-isa.sh)
#   printf '%s\n' "$ISAS" | grep -qx avx512 && run_avx512_checks
#
# Linux reads /proc/cpuinfo (no build). Windows (Git Bash/MSYS/Cygwin) builds
# and runs the TypeLisp cpuid detector (scripts/detect_simd_isa.tl, built on
# stdlib/cpu.tl) with the harness's typelisp ($TYPELISP_BIN, else the published
# stage0) and caches it under $TMPDIR. Unknown hosts print nothing.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

HOST=$(uname -s)
# SSE2 is baseline on x86-64, including Windows hosts using the CPUID probe.
case "$HOST:$(uname -m)" in
    Linux*:x86_64 | MINGW*:x86_64 | MSYS*:x86_64 | CYGWIN*:x86_64)
        echo sse2
        ;;
esac

case "$HOST" in
    Linux*)
        # The kernel only advertises a flag when the CPU+OS can use it.
        if grep -qw avx2 /proc/cpuinfo 2>/dev/null \
            && grep -qw fma /proc/cpuinfo 2>/dev/null; then
            echo avx2
        fi
        if grep -qw avx512f /proc/cpuinfo 2>/dev/null; then echo avx512f; fi
        if grep -qw avx512dq /proc/cpuinfo 2>/dev/null; then echo avx512dq; fi
        if grep -qw avx512bw /proc/cpuinfo 2>/dev/null; then echo avx512bw; fi
        if grep -qw avx512f /proc/cpuinfo 2>/dev/null \
            && grep -qw avx512bw /proc/cpuinfo 2>/dev/null \
            && grep -qw avx512dq /proc/cpuinfo 2>/dev/null \
            && grep -qw fma /proc/cpuinfo 2>/dev/null; then
            echo avx512
        fi
        ;;
    MINGW* | MSYS* | CYGWIN*)
        # No /proc/cpuinfo here: build and run the TypeLisp cpuid detector.
        if [ -n "${TYPELISP_BIN:-}" ]; then
            COMPILER=$TYPELISP_BIN
        else
            . "$ROOT/scripts/lib-stage0.sh"
            COMPILER=$(resolve_stage0_compiler "$ROOT") || exit 1
        fi
        PROBE_SRC="$ROOT/scripts/detect_simd_isa.tl"
        PROBE_EXE="${TMPDIR:-/tmp}/tl-simd-cpuid-probe.exe"
        if [ ! -x "$PROBE_EXE" ] \
            || [ "$PROBE_SRC" -nt "$PROBE_EXE" ] \
            || [ "$ROOT/stdlib/cpu.tl" -nt "$PROBE_EXE" ]; then
            # Build from a temp copy so the compiler's .s/.obj intermediates land
            # beside the copy in TMPDIR rather than polluting the repo tree; the
            # stdlib import still resolves through --stdlib-root.
            PROBE_TMP="${TMPDIR:-/tmp}/tl-simd-detect.tl"
            cp "$PROBE_SRC" "$PROBE_TMP"
            if ! "$COMPILER" build "$PROBE_TMP" -o "$PROBE_EXE" \
                --stdlib-root "$ROOT/stdlib" >/dev/null 2>&1; then
                echo "detect-simd-isa: failed to build TypeLisp cpuid detector with '$COMPILER'" >&2
                exit 1
            fi
        fi
        "$PROBE_EXE"
        ;;
    *)
        # Unknown host: detect nothing; callers skip SIMD execution gracefully.
        : ;;
esac
