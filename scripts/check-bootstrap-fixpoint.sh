#!/usr/bin/env sh
set -eu

# check-bootstrap-fixpoint.sh - selfhost compiler bootstrap fixpoint gate.
#
# A seed TypeLisp compiler builds the full selfhost toolchain (src/main.tl) to
# stage1, and each stage recompiles the same source at --opt-level 2 into the
# next. The gate first compares stage2.s and stage3.s. It stops there when they
# are identical; only a mismatch builds stage4 and requires stage3.s and
# stage4.s to be byte-identical. The newest compiler in the proven fixpoint is
# reused by every downstream gate. Same compile flags as the stage0 publication
# build (build-stage0.sh).
#
# That compare is the whole compiler handoff: it decides which binary every
# downstream gate runs, and nothing after it can change those bytes. The
# embedded-provenance parity phase only feeds the lane's proof and the
# converged compiler envelope, so
# TYPELISP_BOOTSTRAP_PHASE=compiler stops right after the compare (and after
# TYPELISP_BOOTSTRAP_STAGE1_PATH_FILE / TYPELISP_BOOTSTRAP_STAGE2_PATH_FILE are
# written) and TYPELISP_BOOTSTRAP_PHASE=parity re-reads that workdir to prove
# embedded parity. CI runs the two phases as two gates, so the
# downstream gates start on the converged compiler while the proof finishes.
# The default phase `all` runs both in one process, in the historical order.
# TYPELISP_BOOTSTRAP_PHASE=transported replaces the compiler phase in a CI lane
# that restored its sibling lane's stage3 fixpoint into the workdir
# (scripts/lib-ci-bootstrap-transport.sh): it proves those bytes on this runner.
#
# Set TYPELISP_BOOTSTRAP_STAGE1_PATH_FILE / TYPELISP_BOOTSTRAP_STAGE2_PATH_FILE
# to persist the stage1 / converged compiler paths for callers that reuse the
# freshly bootstrapped compilers.
#
# TYPELISP_BOOTSTRAP_SYSROOT_TARGET=<linux-x86_64|windows-x86_64> also builds
# the opt2 prebuilt stdlib sysroot (scripts/build-stdlib-sysroot.sh) of the
# converged compiler into the workdir, with TYPELISP_BOOTSTRAP_SYSROOT_JOBS
# concurrent module assemblies. Stage2 builds it beside stage2 -> stage3.s; see
# bootstrap_start_sysroot.
#
# TYPELISP_BOOTSTRAP_WORKDIR isolates a second bootstrap in the same job, and
# TYPELISP_BOOTSTRAP_SKIP_CLI_SMOKE=1 skips the redundant stage1 CLI surface
# checks for that second run. CI uses these together for the TLCI mutation
# bootstrap gate: TYPELISP_BOOTSTRAP_TLCI_MUTATION=1 turns that isolated second
# run into the same-commit embedded-stdlib mutation handoff witness. It copies
# src/ and stdlib/ below the selected workdir and never edits checked-in
# sources.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

# Host toolchain discovery + assemble/link helpers are shared with the stage0
# self-build (scripts/build-stage0.sh). Sourcing sets HOST_OS / BOOTSTRAP_TARGET
# / OBJ_EXT / BIN_EXT and defines configure_toolchain, run_with_heartbeat, and
# assemble_and_link.
. "$ROOT/scripts/lib-native-link.sh"
native_link_detect_host
# Windows stage links write a COFF TimeDateStamp of 0 instead of the link time,
# so independent CI lanes build byte-identical compilers (#7767 slice 2). Not
# exported: only this script's own links change; #9470 covers the others.
TYPELISP_WINDOWS_LINK_TIMESTAMP=0
. "$ROOT/scripts/lib-bootstrap-fixpoint-control.sh"
. "$ROOT/scripts/lib-build-provenance.sh"
. "$ROOT/scripts/lib-ci-timing.sh"

if [ "$#" -gt 1 ]; then
    echo "usage: $0 [typelisp-binary]" >&2
    exit 2
fi

if [ "$#" -eq 1 ]; then
    COMPILER=$1
elif [ -n "${TYPELISP_BIN:-}" ]; then
    COMPILER=$TYPELISP_BIN
else
    # Local-development fallback: fetch the published self-hosted
    # stage0 (CI passes a fetched/bootstrapped compiler via TYPELISP_BIN).
    . "$ROOT/scripts/lib-stage0.sh"
    COMPILER=$(resolve_stage0_compiler "$ROOT") || exit 1
fi

if [ ! -x "$COMPILER" ]; then
    echo "typelisp compiler is not executable: $COMPILER" >&2
    exit 1
fi

# Some compiles run from a scratch directory, so normalize a caller-provided
# relative path while we are at ROOT.
case "$COMPILER" in
    /* | [A-Za-z]:[\\/]*) ;;
    *) COMPILER="$ROOT/$COMPILER" ;;
esac

BOOTSTRAP_SKIP_CLI_SMOKE=${TYPELISP_BOOTSTRAP_SKIP_CLI_SMOKE:-0}
case "$BOOTSTRAP_SKIP_CLI_SMOKE" in
    0 | 1) ;;
    *)
        echo "TYPELISP_BOOTSTRAP_SKIP_CLI_SMOKE must be 0 or 1" >&2
        exit 2
        ;;
esac
BOOTSTRAP_TLCI_MUTATION=${TYPELISP_BOOTSTRAP_TLCI_MUTATION:-0}
case "$BOOTSTRAP_TLCI_MUTATION" in
    0 | 1) ;;
    *)
        echo "TYPELISP_BOOTSTRAP_TLCI_MUTATION must be 0 or 1" >&2
        exit 2
        ;;
esac
BOOTSTRAP_PHASE=${TYPELISP_BOOTSTRAP_PHASE:-all}
case "$BOOTSTRAP_PHASE" in
    all | compiler | parity | transported) ;;
    *)
        echo "TYPELISP_BOOTSTRAP_PHASE must be all, compiler, parity or transported" >&2
        exit 2
        ;;
esac
# Mutation mode keeps the single-process order: each stage's snapshot inspects
# the image its own stage just built.
if [ "$BOOTSTRAP_TLCI_MUTATION" -eq 1 ] && [ "$BOOTSTRAP_PHASE" != all ]; then
    echo "TYPELISP_BOOTSTRAP_TLCI_MUTATION needs TYPELISP_BOOTSTRAP_PHASE=all" >&2
    exit 2
fi

bootstrap_extra_cfg_args() {
    if [ "$BOOTSTRAP_TLCI_MUTATION" -eq 1 ]; then
        printf '%s\n' --cfg tlci-bootstrap-mutation-witness
    fi
}

assert_contains() {
    file=$1
    needle=$2
    if ! grep -qF "$needle" "$file"; then
        echo "expected '$needle' in $file" >&2
        sed 's/^/  /' "$file" >&2 || true
        exit 1
    fi
}

assemble_and_link_stage2() {
    stdout="$WORKDIR/stage2-link.stdout"
    stderr="$WORKDIR/stage2-link.stderr"
    set +e
    assemble_compiler_output_and_link "$STAGE1_BIN" "stage2" "$STAGE2_ASM" "$STAGE2_OBJ" "$STAGE2_BIN" \
        > "$stdout" 2> "$stderr"
    status=$?
    set -e
    sed 's/^/  /' "$stdout" || true
    if [ "$status" -eq 0 ]; then
        [ ! -s "$stderr" ] || sed 's/^/  /' "$stderr" >&2 || true
        return 0
    fi

    sed 's/^/  /' "$stderr" >&2 || true
    exit "$status"
}

run_stage1_cli_expect_failure() {
    label=$1
    shift
    stdout="$WORKDIR/$label.stdout"
    stderr="$WORKDIR/$label.stderr"
    set +e
    bootstrap_bg_run "$@" > "$stdout" 2> "$stderr"
    status=$?
    set -e
    if [ "$status" -eq 0 ]; then
        echo "stage1 CLI command unexpectedly succeeded: $label" >&2
        echo "stdout:" >&2
        sed 's/^/  /' "$stdout" >&2 || true
        echo "stderr:" >&2
        sed 's/^/  /' "$stderr" >&2 || true
        exit 1
    fi
}

run_stage1_cli_capture() {
    label=$1
    shift
    stdout="$WORKDIR/$label.stdout"
    stderr="$WORKDIR/$label.stderr"
    if ! bootstrap_bg_run "$@" > "$stdout" 2> "$stderr"; then
        echo "stage1 CLI command failed: $label" >&2
        echo "stdout:" >&2
        sed 's/^/  /' "$stdout" >&2 || true
        echo "stderr:" >&2
        sed 's/^/  /' "$stderr" >&2 || true
        exit 1
    fi
}

WORKDIR=${TYPELISP_BOOTSTRAP_WORKDIR:-$ROOT/target/bootstrap-fixpoint}
case "$WORKDIR" in
    /* | [A-Za-z]:[\\/]*) ;;
    *) WORKDIR="$ROOT/$WORKDIR" ;;
esac
case "$WORKDIR" in
    "$ROOT"/target/*) ;;
    *)
        echo "TYPELISP_BOOTSTRAP_WORKDIR must stay below $ROOT/target" >&2
        exit 2
        ;;
esac
bootstrap_require_isolated_workdir() {
    if [ -e "$WORKDIR/stdlib" ] || [ -L "$WORKDIR/stdlib" ]; then
        echo "bootstrap workdir contains a stdlib path: $WORKDIR/stdlib" >&2
        return 1
    fi
}
bootstrap_require_isolated_workdir
# The compiler phase owns the workdir. The parity phase reads the compiler it
# produced and the assembly it left there, so it never wipes them, and the
# transported phase proves the restored workdir in place.
if [ "$BOOTSTRAP_PHASE" = parity ] || [ "$BOOTSTRAP_PHASE" = transported ]; then
    if [ ! -d "$WORKDIR" ]; then
        echo "bootstrap $BOOTSTRAP_PHASE phase needs a finished compiler phase workdir: $WORKDIR" >&2
        exit 1
    fi
else
    rm -rf "$WORKDIR"
    mkdir -p "$WORKDIR"
fi
configure_toolchain linker-only

BOOTSTRAP_SOURCE_ROOT=$ROOT
BOOTSTRAP_ORIGINAL_SENTINEL=core-when-missing-body
BOOTSTRAP_MUTATION_SENTINEL=core-when-missing-body-mutated
if [ "$BOOTSTRAP_TLCI_MUTATION" -eq 1 ]; then
    BOOTSTRAP_SOURCE_ROOT="$WORKDIR/tlci-mutation-tree"
    mkdir -p "$BOOTSTRAP_SOURCE_ROOT"
    cp -R "$ROOT/src" "$BOOTSTRAP_SOURCE_ROOT/src"
    cp -R "$ROOT/stdlib" "$BOOTSTRAP_SOURCE_ROOT/stdlib"
    MUTATION_SOURCE="$BOOTSTRAP_SOURCE_ROOT/stdlib/core_macros.tl"
    if [ "$(grep -Fc "\"$BOOTSTRAP_ORIGINAL_SENTINEL\"" "$MUTATION_SOURCE")" -ne 1 ]; then
        echo "bootstrap tlci mutation expected one original when sentinel" >&2
        exit 1
    fi
    sed \
        's/core-when-missing-body/core-when-missing-body-mutated/' \
        "$MUTATION_SOURCE" > "$MUTATION_SOURCE.tmp"
    mv "$MUTATION_SOURCE.tmp" "$MUTATION_SOURCE"
    if [ "$(grep -Fc "\"$BOOTSTRAP_MUTATION_SENTINEL\"" "$MUTATION_SOURCE")" -ne 1 ]; then
        echo "bootstrap tlci mutation did not install its changed body witness" >&2
        exit 1
    fi
    echo "[bootstrap] isolated stdlib mutation prepared: stdlib.core_macros/when"
fi
# Fatal sites retain source paths in release builds. Use the same logical
# paths when a compile addresses the sources from its isolated cwd.
BOOTSTRAP_REMAP_ROOT=$BOOTSTRAP_SOURCE_ROOT
if [ "$HOST_OS" = windows ]; then
    BOOTSTRAP_REMAP_ROOT=$(cygpath -am "$BOOTSTRAP_REMAP_ROOT")
fi
BOOTSTRAP_REMAP_PATH_PREFIX="$BOOTSTRAP_REMAP_ROOT/="

BOOTSTRAP_STDLIB_ROOT="$BOOTSTRAP_SOURCE_ROOT/stdlib"
BOOTSTRAP_COMPILER_ROOT="$BOOTSTRAP_SOURCE_ROOT/src"
export TYPELISP_EMBEDDED_STDLIB_SOURCE_MANIFEST="$BOOTSTRAP_REMAP_ROOT/src/compiler_embedded_stdlib_payload.tl"
BOOTSTRAP_SRC_ABS="$BOOTSTRAP_COMPILER_ROOT/main.tl"
BOOTSTRAP_SRC=src/main.tl
if [ "$BOOTSTRAP_TLCI_MUTATION" -eq 1 ]; then
    BOOTSTRAP_SRC=$BOOTSTRAP_SRC_ABS
fi
BOOTSTRAP_EMBEDDED_WORKDIR="$BOOTSTRAP_SOURCE_ROOT/target/embedded-stdlib-tlci"
BOOTSTRAP_EMBEDDED_IMAGE="$BOOTSTRAP_EMBEDDED_WORKDIR/stdlib.tlci"

# Every converged compiler records its commit separately from the exact source
# tree used for frontend/image admission. Keep these beside the selected src/
# tree because compiler_build_identity includes it through src/../target.
# The parity phase stamps nothing: both stage3.s and the envelope were built
# with the identity the compiler phase wrote. The transported phase keeps the
# restored stamps, which the consumer checked against HEAD and HEAD^{tree}.
BUILD_IDENTITY=
BUILD_PRODUCER_IDENTITY=
if [ "$BOOTSTRAP_PHASE" != parity ] && [ "$BOOTSTRAP_PHASE" != transported ]; then
    BUILD_IDENTITY=$(build_provenance_hash "$0")
    BUILD_PRODUCER_IDENTITY=$(build_provenance_hash "$0" 'HEAD^{tree}')
    mkdir -p "$BOOTSTRAP_SOURCE_ROOT/target/build-stage0"
    printf '%s' "$BUILD_IDENTITY" \
        > "$BOOTSTRAP_SOURCE_ROOT/target/build-stage0/git-hash.txt"
    printf '%s' "$BUILD_PRODUCER_IDENTITY" \
        > "$BOOTSTRAP_SOURCE_ROOT/target/build-stage0/tree-hash.txt"
fi

STAGE1_ASM="$WORKDIR/stage1.s"
STAGE1_OBJ="$WORKDIR/stage1.$OBJ_EXT"
STAGE1_BIN="$WORKDIR/stage1$BIN_EXT"
STAGE2_ASM="$WORKDIR/stage2.s"
STAGE2_OBJ="$WORKDIR/stage2.$OBJ_EXT"
STAGE2_BIN="$WORKDIR/stage2$BIN_EXT"
STAGE3_ASM="$WORKDIR/stage3.s"
STAGE3_OBJ="$WORKDIR/stage3.$OBJ_EXT"
STAGE3_BIN="$WORKDIR/stage3$BIN_EXT"
STAGE4_ASM="$WORKDIR/stage4.s"
STAGE4_OBJ="$WORKDIR/stage4.$OBJ_EXT"
STAGE4_BIN="$WORKDIR/stage4$BIN_EXT"
# GNU ld records the input object basename in the ELF symbol table. Use the
# same basename for each independent link so equal objects yield equal
# binaries and can share the exact-binary TLCI tool cache.
if [ "$HOST_OS" = linux ]; then
    if [ "$BOOTSTRAP_PHASE" != parity ]; then
        mkdir -p "$WORKDIR/stage2-object" "$WORKDIR/stage3-object" "$WORKDIR/stage4-object"
    fi
    STAGE2_OBJ="$WORKDIR/stage2-object/compiler.$OBJ_EXT"
    STAGE3_OBJ="$WORKDIR/stage3-object/compiler.$OBJ_EXT"
    STAGE4_OBJ="$WORKDIR/stage4-object/compiler.$OBJ_EXT"
fi
STAGE1_CLI_SRC="$WORKDIR/stage1_cli_smoke.tl"
STAGE1_CLI_ASM="$WORKDIR/stage1_cli_smoke.s"
STAGE1_CLI_DEBUG_ASM="$WORKDIR/stage1_cli_debug.s"
STAGE1_CLI_DEBUG_SHORT_ASM="$WORKDIR/stage1_cli_debug_short.s"
STAGE1_CLI_DEBUG_OBJ="$WORKDIR/stage1_cli_debug.$OBJ_EXT"
STAGE1_CLI_DIRECT_ASM="$WORKDIR/stage1_cli_direct.s"
STAGE1_CLI_IR="$WORKDIR/stage1_cli_smoke.ir"

BOOTSTRAP_BG_PID=
BOOTSTRAP_BG_CHILD_PID=
BOOTSTRAP_SYSROOT_PID=
bootstrap_cleanup_bg() {
    if [ -n "$BOOTSTRAP_SYSROOT_PID" ]; then
        kill "$BOOTSTRAP_SYSROOT_PID" 2>/dev/null || true
        wait "$BOOTSTRAP_SYSROOT_PID" 2>/dev/null || true
        BOOTSTRAP_SYSROOT_PID=
    fi
    if [ -n "$BOOTSTRAP_BG_CHILD_PID" ]; then
        kill "$BOOTSTRAP_BG_CHILD_PID" 2>/dev/null || true
    fi
    if [ -n "$BOOTSTRAP_BG_PID" ]; then
        kill "$BOOTSTRAP_BG_PID" 2>/dev/null || true
    fi
    if [ -n "$BOOTSTRAP_BG_CHILD_PID" ]; then
        wait "$BOOTSTRAP_BG_CHILD_PID" 2>/dev/null || true
        BOOTSTRAP_BG_CHILD_PID=
    fi
    if [ -n "$BOOTSTRAP_BG_PID" ]; then
        wait "$BOOTSTRAP_BG_PID" 2>/dev/null || true
        BOOTSTRAP_BG_PID=
    fi
}
bootstrap_bg_install_traps() {
    BOOTSTRAP_BG_PID=
    BOOTSTRAP_BG_CHILD_PID=
    BOOTSTRAP_SYSROOT_PID=
    trap 'bootstrap_cleanup_bg' EXIT
    trap 'trap "" HUP INT TERM; bootstrap_cleanup_bg; exit 1' HUP INT TERM
}
bootstrap_bg_run() {
    _bgr_rc=0
    "$@" &
    BOOTSTRAP_BG_CHILD_PID=$!
    wait "$BOOTSTRAP_BG_CHILD_PID" || _bgr_rc=$?
    BOOTSTRAP_BG_CHILD_PID=
    return "$_bgr_rc"
}
trap 'bootstrap_cleanup_bg' EXIT
trap 'trap "" HUP INT TERM; bootstrap_cleanup_bg; exit 1' HUP INT TERM

bootstrap_join_bg() {
    _bjb_label=$1
    _bjb_timing=$2
    _bjb_stdout=$3
    _bjb_stderr=$4
    _bjb_rc=0
    if [ -n "$BOOTSTRAP_BG_PID" ]; then
        wait "$BOOTSTRAP_BG_PID" || _bjb_rc=$?
        BOOTSTRAP_BG_PID=
    fi
    [ ! -s "$_bjb_stdout" ] || cat "$_bjb_stdout"
    [ ! -s "$_bjb_stderr" ] || cat "$_bjb_stderr" >&2
    if ci_timing_enabled && [ -s "$_bjb_timing" ]; then
        cat "$_bjb_timing" >> "$TYPELISP_CI_TIMING_FILE"
    fi
    if [ "$_bjb_rc" -ne 0 ]; then
        echo "[bootstrap] overlapped step failed ($_bjb_label, exit $_bjb_rc)" >&2
        return "$_bjb_rc"
    fi
}

build_bootstrap_embedded_stdlib() {
    _bbes_compiler=$1
    _bbes_workdir=${2:-$BOOTSTRAP_EMBEDDED_WORKDIR}
    _bbes_image=${3:-$BOOTSTRAP_EMBEDDED_IMAGE}
    bootstrap_bg_run env \
        TYPELISP_EMBEDDED_STDLIB_SOURCE_ROOT="$BOOTSTRAP_SOURCE_ROOT" \
        TYPELISP_EMBEDDED_STDLIB_WORKDIR="$_bbes_workdir" \
        "$ROOT/scripts/build-embedded-stdlib-tlci.sh" \
        "$_bbes_compiler" "$_bbes_image" "$HOST_OS"
}

# Keep the stage2 outputs together under the bootstrap workdir, independent
# of the shared image paths later gates can overwrite. The compiler phase
# publishes the receipt after proving the fixpoint.
build_bootstrap_stage2_image() {
    _bs2_workdir=${1:-$BOOTSTRAP_EMBEDDED_WORKDIR}
    _bs2_image=${2:-$BOOTSTRAP_EMBEDDED_IMAGE}
    if [ "$BOOTSTRAP_TLCI_MUTATION" -eq 1 ]; then
        build_bootstrap_embedded_stdlib "$STAGE2_BIN" "$_bs2_workdir" "$_bs2_image"
        return
    fi
    _receipt_dir="$WORKDIR/stage2-embedded-stdlib"
    mkdir -p "$_receipt_dir"
    _producer_sha256=$(sha256sum -b < "$STAGE2_BIN")
    build_bootstrap_embedded_stdlib "$STAGE2_BIN" "$_bs2_workdir" "$_bs2_image" > "$_receipt_dir/coverage.txt"
    cat "$_receipt_dir/coverage.txt"
    cp "$_bs2_image" "$_receipt_dir/stdlib.tlci"
    cp "$_bs2_image.tlch" "$_receipt_dir/stdlib.tlci.tlch"
    _source_hash=$(cat "$_bs2_workdir/source-hash.txt")
    _builder_key=$(cat "$_bs2_workdir/builder-key.txt")
    printf '%s|%s|%s|%s\n' "$HOST_OS" "${_producer_sha256%% *}" "$_source_hash" "$_builder_key" \
        > "$_receipt_dir/receipt.tmp"
}

sync_bootstrap_embedded_dir() {
    _sbed_src_dir=$1
    _sbed_src_image=$2
    mkdir -p "$BOOTSTRAP_EMBEDDED_WORKDIR" || return $?
    cp "$_sbed_src_image" "$BOOTSTRAP_EMBEDDED_IMAGE" || return $?
    cp "$_sbed_src_image.tlch" "$BOOTSTRAP_EMBEDDED_IMAGE.tlch" || return $?
    for _sbed_name in source-hash.txt builder-key.txt modules.txt "prelude-surface-$HOST_OS.rodata"; do
        if [ -f "$_sbed_src_dir/$_sbed_name" ]; then
            cp "$_sbed_src_dir/$_sbed_name" "$BOOTSTRAP_EMBEDDED_WORKDIR/$_sbed_name" || return $?
        fi
    done
}

publish_bootstrap_stage2_image() {
    [ "$BOOTSTRAP_TLCI_MUTATION" -eq 0 ] || return 0
    _receipt_dir="$WORKDIR/stage2-embedded-stdlib"
    mv -f "$_receipt_dir/receipt.tmp" "$_receipt_dir/receipt"
}

# A mutation compile runs from the mutation tree's root, so the loader's
# cwd-relative stdlib fallback reads the mutated copy, never the checkout's.
# Symbols of stdlib modules loaded from disk derive from their path relative to
# the cwd (#8430); from the tree root they get the canonical names the embedded
# stdlib gives them, so stage2.s can equal stage3.s as in the ordinary bootstrap.
run_bootstrap_compile_only() {
    _btc_label=$1
    shift
    if [ "$BOOTSTRAP_TLCI_MUTATION" -eq 1 ]; then
        run_with_heartbeat \
            "$_btc_label" env -C "$BOOTSTRAP_SOURCE_ROOT" TYPELISP_SYSROOT=none TYPELISP_REMAP_PATH_PREFIX="$BOOTSTRAP_REMAP_PATH_PREFIX" "$@" || return $?
    else
        case "$_btc_label" in
            'stage2 -> stage3.s' | 'stage3 -> stage4.s')
                bootstrap_require_isolated_workdir || return $?
                run_with_heartbeat "$_btc_label" env -u TYPELISP_STDLIB_ROOT -C "$WORKDIR" TYPELISP_SYSROOT=none TYPELISP_REMAP_PATH_PREFIX="$BOOTSTRAP_REMAP_PATH_PREFIX" "$@" || return $?
                ;;
            *)
                run_with_heartbeat "$_btc_label" env TYPELISP_SYSROOT=none TYPELISP_REMAP_PATH_PREFIX="$BOOTSTRAP_REMAP_PATH_PREFIX" "$@" || return $?
                ;;
        esac
    fi
}

record_bootstrap_compile() {
    _btc_label=$1
    shift
    if [ -n "${TYPELISP_CI_BOOTSTRAP_ENVELOPE_DIR:-}" ]; then
        [ "$BOOTSTRAP_TLCI_MUTATION" -eq 0 ] || return 1
        case "$_btc_label" in
            'stage0 -> stage1.s') _btc_stage=stage1 ;;
            'stage1 -> stage2.s') _btc_stage=stage2 ;;
            'stage2 -> stage3.s') _btc_stage=stage3 ;;
            'stage3 -> stage4.s') _btc_stage=stage4 ;;
            *) return 1 ;;
        esac
        ci_timing_run "$_btc_stage" artifact-record \
            "$ROOT/scripts/ci-compiler-artifact.sh" record "$ROOT" \
            "$TYPELISP_CI_BOOTSTRAP_ENVELOPE_DIR" "$HOST_OS" "$_btc_stage" "$@"
    fi
}

run_bootstrap_compile() {
    run_bootstrap_compile_only "$@" || return $?
    record_bootstrap_compile "$@"
}

bootstrap_tlci_mutation_snapshot() {
    if [ "$BOOTSTRAP_TLCI_MUTATION" -eq 0 ]; then
        return 0
    fi
    _btms_label=$1
    _btms_compiler=$2
    _btms_workdir=${3:-$BOOTSTRAP_EMBEDDED_WORKDIR}
    _btms_image=${4:-$BOOTSTRAP_EMBEDDED_IMAGE}
    _btms_identity=$("$_btms_compiler" --producer-identity | tr -d '\r\n')
    bootstrap_tlci_require_identity \
        "$_btms_identity" "$BUILD_PRODUCER_IDENTITY" "$_btms_label producer"
    _btms_inspect="$WORKDIR/tlci-mutation-$_btms_label.inspect"
    "$_btms_compiler" inspect "$_btms_image" > "$_btms_inspect"
    assert_contains \
        "$_btms_inspect" \
        "surface-trust-producer-identity: $BUILD_PRODUCER_IDENTITY"
    assert_contains \
        "$_btms_inspect" \
        "producer-compiler-identity: $BUILD_PRODUCER_IDENTITY"
    if ! grep -aFq "$BOOTSTRAP_MUTATION_SENTINEL" \
        "$_btms_image"; then
        echo "bootstrap tlci image does not contain the changed transformer body" >&2
        exit 1
    fi
    cp \
        "$_btms_image" \
        "$WORKDIR/tlci-mutation-$_btms_label.tlci"
    cp \
        "$_btms_image.tlch" \
        "$WORKDIR/tlci-mutation-$_btms_label.tlci.tlch"
    cp \
        "$_btms_workdir/source-hash.txt" \
        "$WORKDIR/tlci-mutation-$_btms_label.source-hash"
    if [ "$_btms_label" = stage1 ]; then
        _btms_pristine_hash=$(
            while IFS= read -r _btms_module_path; do
                _btms_source_path="$ROOT/stdlib/$_btms_module_path"
                _btms_source_size=$(wc -c < "$_btms_source_path" | tr -d ' ')
                printf '%s\000%s\000' "$_btms_module_path" "$_btms_source_size"
                cat "$_btms_source_path"
            done < "$_btms_workdir/modules.txt" | git hash-object --stdin
        )
        _btms_mutated_hash=$(cat \
            "$WORKDIR/tlci-mutation-stage1.source-hash")
        if [ "$_btms_pristine_hash" = "$_btms_mutated_hash" ]; then
            echo "bootstrap tlci mutation did not change the source-set hash" >&2
            exit 1
        fi
    fi
    if [ "$_btms_label" != stage1 ]; then
        bootstrap_tlci_require_same_artifact \
            "$WORKDIR/tlci-mutation-stage1.tlci" \
            "$WORKDIR/tlci-mutation-$_btms_label.tlci" \
            "stage1/$_btms_label image"
        bootstrap_tlci_require_same_artifact \
            "$WORKDIR/tlci-mutation-stage1.tlci.tlch" \
            "$WORKDIR/tlci-mutation-$_btms_label.tlci.tlch" \
            "stage1/$_btms_label envelope"
        bootstrap_tlci_require_same_artifact \
            "$WORKDIR/tlci-mutation-stage1.source-hash" \
            "$WORKDIR/tlci-mutation-$_btms_label.source-hash" \
            "stage1/$_btms_label source hash"
        bootstrap_tlci_require_same_artifact \
            "$WORKDIR/tlci-mutation-stage1.inspect" \
            "$_btms_inspect" \
            "stage1/$_btms_label inspected provenance"
    fi
}

bootstrap_tlci_mutation_source_route() {
    if [ "$BOOTSTRAP_TLCI_MUTATION" -eq 0 ]; then
        return 0
    fi
    echo "[bootstrap] mutation witness: stage1 interpreted source route"
    _btsr_cwd="$WORKDIR/tlci-mutation-source-cwd"
    mkdir -p "$_btsr_cwd"
    (
        cd "$_btsr_cwd"
        unset TYPELISP_STDLIB_ROOT
        run_stage1_cli_expect_failure \
            tlci-mutation-stage1-source \
            env TYPELISP_TLCI_MUTATION_WITNESS=1 \
            "$STAGE1_BIN" check \
            "$ROOT/tools/embedded-stdlib-tlci/bootstrap-mutation-witness.tl" \
            --stdlib-root "$BOOTSTRAP_STDLIB_ROOT" \
            --stdlib-root "$BOOTSTRAP_COMPILER_ROOT"
    )
    assert_contains \
        "$WORKDIR/tlci-mutation-stage1-source.stderr" \
        "$BOOTSTRAP_MUTATION_SENTINEL"
    bootstrap_tlci_require_route \
        "$WORKDIR/tlci-mutation-stage1-source.stderr" \
        stdlib.core_macros/when source interpreted
}

bootstrap_tlci_mutation_native_route() {
    if [ "$BOOTSTRAP_TLCI_MUTATION" -eq 0 ]; then
        return 0
    fi
    echo "[bootstrap] mutation witness: stage2 embedded native route"
    _btmn_cwd="$WORKDIR/tlci-mutation-native-cwd"
    mkdir -p "$_btmn_cwd"
    (
        cd "$_btmn_cwd"
        unset TYPELISP_STDLIB_ROOT
        run_stage1_cli_expect_failure \
            tlci-mutation-stage2-native \
            env TYPELISP_TLCI_MUTATION_WITNESS=1 \
            "$STAGE2_BIN" check \
            "$ROOT/tools/embedded-stdlib-tlci/bootstrap-mutation-witness.tl" \
            --stdlib-root "$BOOTSTRAP_COMPILER_ROOT"
    )
    assert_contains \
        "$WORKDIR/tlci-mutation-stage2-native.stderr" \
        "$BOOTSTRAP_MUTATION_SENTINEL"
    bootstrap_tlci_require_route \
        "$WORKDIR/tlci-mutation-stage2-native.stderr" \
        stdlib.core_macros/when native value
}

cat > "$STAGE1_CLI_SRC" <<'EOF'
(define (main) : i64 42)
EOF

write_stage1_path() {
    if [ -n "${TYPELISP_BOOTSTRAP_STAGE1_PATH_FILE:-}" ]; then
        STAGE1_PATH_DIR=$(dirname -- "$TYPELISP_BOOTSTRAP_STAGE1_PATH_FILE")
        mkdir -p "$STAGE1_PATH_DIR"
        printf '%s\n' "$STAGE1_BIN" > "$TYPELISP_BOOTSTRAP_STAGE1_PATH_FILE"
        echo "[bootstrap] stage1 compiler: $STAGE1_BIN"
    fi
}

# Hand every downstream gate the newest compiler that participated in the
# proven fixpoint: stage3 for an early stage2.s == stage3.s fixpoint, otherwise
# stage4 after the fallback stage3.s == stage4.s proof. The env var name is
# retained for compatibility with ci-verify.sh.
write_bootstrap_compiler_path() {
    if [ -n "${TYPELISP_BOOTSTRAP_STAGE2_PATH_FILE:-}" ]; then
        STAGE2_PATH_DIR=$(dirname -- "$TYPELISP_BOOTSTRAP_STAGE2_PATH_FILE")
        mkdir -p "$STAGE2_PATH_DIR"
        printf '%s\n' "$BOOTSTRAP_COMPILER_BIN" > "$TYPELISP_BOOTSTRAP_STAGE2_PATH_FILE"
        echo "[bootstrap] bootstrapped compiler handed to gates ($BOOTSTRAP_COMPILER_STAGE): $BOOTSTRAP_COMPILER_BIN"
    fi
}

check_stage1_compile_cli() {
    echo "[bootstrap] stage1 compile CLI smoke"
    run_stage1_cli_capture \
        stage1-compile-command \
        "$STAGE1_BIN" compile "$STAGE1_CLI_SRC" \
        --target "$BOOTSTRAP_TARGET" \
        $(native_target_cfg_args) \
        --backend-mode scalar \
        --opt-level 0 \
        --stdlib-root "$BOOTSTRAP_STDLIB_ROOT" \
        --stdlib-root "$BOOTSTRAP_COMPILER_ROOT"
    [ -s "$STAGE1_CLI_ASM" ] || {
        echo "stage1 compile command did not write default assembly: $STAGE1_CLI_ASM" >&2
        exit 1
    }
    assert_contains "$STAGE1_CLI_ASM" "main:"
    if grep -Eq '\.(loc|cv_loc|cfi_startproc)' "$STAGE1_CLI_ASM"; then
        echo "stage1 compile emitted debug directives without --debug" >&2
        exit 1
    fi

    (cd "$WORKDIR" && run_stage1_cli_capture \
        stage1-compile-debug \
        "$STAGE1_BIN" compile stage1_cli_smoke.tl \
        -o "$STAGE1_CLI_DEBUG_ASM" \
        --debug \
        --target "$BOOTSTRAP_TARGET" \
        $(native_target_cfg_args) \
        --backend-mode scalar \
        --opt-level 2 \
        --stdlib-root "$BOOTSTRAP_STDLIB_ROOT" \
        --stdlib-root "$BOOTSTRAP_COMPILER_ROOT")
    (cd "$WORKDIR" && run_stage1_cli_capture \
        stage1-compile-debug-short \
        "$STAGE1_BIN" compile stage1_cli_smoke.tl \
        -o "$STAGE1_CLI_DEBUG_SHORT_ASM" \
        -g \
        --target "$BOOTSTRAP_TARGET" \
        $(native_target_cfg_args) \
        --backend-mode scalar \
        --opt-level 2 \
        --stdlib-root "$BOOTSTRAP_STDLIB_ROOT" \
        --stdlib-root "$BOOTSTRAP_COMPILER_ROOT")
    cmp "$STAGE1_CLI_DEBUG_ASM" "$STAGE1_CLI_DEBUG_SHORT_ASM"
    if [ "$HOST_OS" = windows ]; then
        assert_contains "$STAGE1_CLI_DEBUG_ASM" ".cv_file "
        assert_contains "$STAGE1_CLI_DEBUG_ASM" ".cv_loc "
        assert_contains "$STAGE1_CLI_DEBUG_ASM" ".cv_filechecksums"
        assert_contains "$STAGE1_CLI_DEBUG_ASM" ".cv_linetable "
        "$STAGE1_BIN" assemble "$STAGE1_CLI_DEBUG_ASM" -o "$STAGE1_CLI_DEBUG_OBJ" --target windows-x86_64
    else
        assert_contains "$STAGE1_CLI_DEBUG_ASM" ".file "
        assert_contains "$STAGE1_CLI_DEBUG_ASM" ".loc "
        assert_contains "$STAGE1_CLI_DEBUG_ASM" ".cfi_startproc"
        assert_contains "$STAGE1_CLI_DEBUG_ASM" ".cfi_endproc"
        "$STAGE1_BIN" assemble "$STAGE1_CLI_DEBUG_ASM" -o "$STAGE1_CLI_DEBUG_OBJ"
        readelf --debug-dump=rawline "$STAGE1_CLI_DEBUG_OBJ" |
            grep -qF "$STAGE1_CLI_SRC"
        readelf --debug-dump=decodedline "$STAGE1_CLI_DEBUG_OBJ" |
            grep -qF "stage1_cli_smoke.tl"
        readelf --debug-dump=frames "$STAGE1_CLI_DEBUG_OBJ" |
            grep -qF "DW_CFA_def_cfa_register"
    fi

    run_stage1_cli_capture \
        stage1-compile-emit-ir \
        "$STAGE1_BIN" compile "$STAGE1_CLI_SRC" --emit-ir --target "$BOOTSTRAP_TARGET" $(native_target_cfg_args) --stdlib-root "$BOOTSTRAP_STDLIB_ROOT"
    [ -s "$STAGE1_CLI_IR" ] || {
        echo "stage1 compile --emit-ir did not write default IR: $STAGE1_CLI_IR" >&2
        exit 1
    }
    assert_contains "$STAGE1_CLI_IR" "typelisp-ir-summary v1"

    run_stage1_cli_capture stage1-help "$STAGE1_BIN" help
    assert_contains "$WORKDIR/stage1-help.stderr" "Usage:"
    assert_contains "$WORKDIR/stage1-help.stderr" "typelisp compile"

    run_stage1_cli_expect_failure stage1-missing-command "$STAGE1_BIN"
    assert_contains "$WORKDIR/stage1-missing-command.stderr" "Usage:"

    run_stage1_cli_expect_failure stage1-missing-source "$STAGE1_BIN" compile
    assert_contains "$WORKDIR/stage1-missing-source.stderr" "compile: expected source path"

    run_stage1_cli_capture stage1-check "$STAGE1_BIN" check "$STAGE1_CLI_SRC" --stdlib-root "$BOOTSTRAP_STDLIB_ROOT"
    assert_contains "$WORKDIR/stage1-check.stdout" "Type checking passed!"

    run_stage1_cli_expect_failure stage1-unknown-command "$STAGE1_BIN" definitely-not-a-command
    assert_contains "$WORKDIR/stage1-unknown-command.stderr" "typelisp: unknown subcommand definitely-not-a-command"
    assert_contains "$WORKDIR/stage1-unknown-command.stderr" "Usage:"
}

check_stage2_embedded_stdlib() {
    echo "[bootstrap] stage2 embedded stdlib smoke"
    run_stage1_cli_capture \
        stage2-inspect-embedded-stdlib-tlci \
        "$STAGE2_BIN" inspect embedded:stdlib.tlci
    if ! grep -Fxq "embedded-loader-macro-count: 218" \
        "$WORKDIR/stage2-inspect-embedded-stdlib-tlci.stdout"; then
        echo "expected exactly 218 embedded stdlib macro identities" >&2
        exit 1
    fi
    assert_contains \
        "$WORKDIR/stage2-inspect-embedded-stdlib-tlci.stdout" \
        "package-name: stdlib"

    NO_ROOT_DIR="$WORKDIR/stage2-no-root-stdlib"
    mkdir -p "$NO_ROOT_DIR"
    cat > "$NO_ROOT_DIR/main.tl" <<'EOF'
(import stdlib.string)
(define (main) : i64 (string.string-length "abc"))
EOF
    (
        cd "$NO_ROOT_DIR"
        unset TYPELISP_STDLIB_ROOT
        run_stage1_cli_capture stage2-check-embedded-stdlib "$STAGE2_BIN" check main.tl
    )
    assert_contains "$WORKDIR/stage2-check-embedded-stdlib.stdout" "Type checking passed!"

    LOCAL_PRELUDE_DIR="$WORKDIR/stage2-local-prelude-shadow"
    mkdir -p "$LOCAL_PRELUDE_DIR/stdlib"
    cat > "$LOCAL_PRELUDE_DIR/stdlib/runtime.tl" <<'EOF'
)
EOF
    cat > "$LOCAL_PRELUDE_DIR/stdlib/core_macros.tl" <<'EOF'
)
EOF
    cat > "$LOCAL_PRELUDE_DIR/main.tl" <<'EOF'
(define (main) : i64 42)
EOF
    (
        cd "$LOCAL_PRELUDE_DIR"
        unset TYPELISP_STDLIB_ROOT
        run_stage1_cli_capture \
            stage2-check-embedded-prelude-over-local \
            "$STAGE2_BIN" check main.tl
        run_stage1_cli_capture \
            stage2-compile-embedded-prelude-over-local \
            "$STAGE2_BIN" compile main.tl
    )
    assert_contains \
        "$WORKDIR/stage2-check-embedded-prelude-over-local.stdout" \
        "Type checking passed!"
    assert_contains \
        "$WORKDIR/stage2-compile-embedded-prelude-over-local.stdout" \
        "Wrote main.s"
    (
        cd "$LOCAL_PRELUDE_DIR"
        TYPELISP_STDLIB_ROOT="$LOCAL_PRELUDE_DIR/stdlib"
        export TYPELISP_STDLIB_ROOT
        run_stage1_cli_expect_failure \
            stage2-compile-env-prelude-root \
            "$STAGE2_BIN" compile main.tl
    )
    assert_contains \
        "$WORKDIR/stage2-compile-env-prelude-root.stderr" \
        "stdlib/runtime.tl"

    ENV_ROOT="$WORKDIR/stage2-env-stdlib"
    mkdir -p "$ENV_ROOT"
    cat > "$ENV_ROOT/string.tl" <<'EOF'
(define (custom-root-sentinel) : i64 7)
EOF
    cat > "$NO_ROOT_DIR/env-root.tl" <<'EOF'
(import stdlib.string)
(define (main) : i64 (string.custom-root-sentinel))
EOF
    (
        cd "$NO_ROOT_DIR"
        TYPELISP_STDLIB_ROOT="$ENV_ROOT"
        export TYPELISP_STDLIB_ROOT
        run_stage1_cli_capture stage2-check-env-stdlib-root "$STAGE2_BIN" check env-root.tl
    )
    assert_contains "$WORKDIR/stage2-check-env-stdlib-root.stdout" "Type checking passed!"

    CLI_ROOT="$WORKDIR/stage2-cli-stdlib"
    mkdir -p "$CLI_ROOT"
    cat > "$CLI_ROOT/string.tl" <<'EOF'
(define (cli-root-sentinel) : i64 11)
EOF
    cat > "$NO_ROOT_DIR/cli-over-env.tl" <<'EOF'
(import stdlib.string)
(define (main) : i64 (string.cli-root-sentinel))
EOF
    (
        cd "$NO_ROOT_DIR"
        TYPELISP_STDLIB_ROOT="$ENV_ROOT"
        export TYPELISP_STDLIB_ROOT
        run_stage1_cli_capture \
            stage2-check-cli-stdlib-root-over-env \
            "$STAGE2_BIN" check cli-over-env.tl --stdlib-root "$CLI_ROOT"
    )
    assert_contains "$WORKDIR/stage2-check-cli-stdlib-root-over-env.stdout" "Type checking passed!"

    LOCAL_SHADOW_DIR="$WORKDIR/stage2-local-stdlib-shadow"
    mkdir -p "$LOCAL_SHADOW_DIR/stdlib"
    cat > "$LOCAL_SHADOW_DIR/stdlib/string.tl" <<'EOF'
(define (local-root-sentinel) : i64 13)
EOF
    cat > "$LOCAL_SHADOW_DIR/main.tl" <<'EOF'
(import stdlib.string)
(define (main) : i64 (string.local-root-sentinel))
EOF
    (
        cd "$LOCAL_SHADOW_DIR"
        TYPELISP_STDLIB_ROOT="$ENV_ROOT"
        export TYPELISP_STDLIB_ROOT
        run_stage1_cli_capture \
            stage2-check-local-stdlib-shadow \
            "$STAGE2_BIN" check main.tl --stdlib-root "$CLI_ROOT"
    )
    assert_contains "$WORKDIR/stage2-check-local-stdlib-shadow.stdout" "Type checking passed!"
}

# Bootstrap the full toolchain entry with the same flags as the stage0
# publication build (scripts/build-stage0.sh), so the converged compiler here is
# the branch-built equivalent of a published stage0 and CI can run every
# downstream gate on it.

# opt2 bootstrap. First test the common stage2.s == stage3.s fixpoint. A backend
# codegen fix can take another self-host round to propagate from an unconverged
# seed, so build stage4 only as a fallback and then require stage3.s == stage4.s.
# Each step records a ci-timing row under the running gate: CASE is the stage
# whose compiler runs, PHASE the step. Mutation-only steps record only in the
# mutation bootstrap.
#
# When timing is on (hosted CI), ci_timing_run turns errexit off around the
# command so it can record the row. The steps are shell functions whose checks
# rely on errexit (cmp, as, readelf | grep, subshell exits), so each runs in its
# own errexit subshell: any failing command still fails the step, with or
# without timing. No step sets a variable that later code reads.
bootstrap_step() {
    _bs_case=$1
    _bs_phase=$2
    shift 2
    ci_timing_run "$_bs_case" "$_bs_phase" bootstrap_step_errexit "$@"
}

bootstrap_step_errexit() {
    _bse_rc=0
    (
        set -e
        bootstrap_bg_install_traps
        "$@"
    ) &
    BOOTSTRAP_BG_CHILD_PID=$!
    wait "$BOOTSTRAP_BG_CHILD_PID" || _bse_rc=$?
    BOOTSTRAP_BG_CHILD_PID=
    return "$_bse_rc"
}

bootstrap_mutation_step() {
    [ "$BOOTSTRAP_TLCI_MUTATION" -eq 1 ] || return 0
    bootstrap_step "$@"
}

bootstrap_build_stage4() {
    bootstrap_step stage3 image build_bootstrap_embedded_stdlib "$STAGE3_BIN"
    bootstrap_mutation_step stage3 snapshot \
        bootstrap_tlci_mutation_snapshot stage3 "$STAGE3_BIN"
    echo "[bootstrap] stage3 -> stage4.s"
    bootstrap_step stage3 compile run_bootstrap_compile "stage3 -> stage4.s" "$STAGE3_BIN" compile "$BOOTSTRAP_SRC_ABS" -o "$STAGE4_ASM" --target "$BOOTSTRAP_TARGET" $(native_target_cfg_args) $(bootstrap_extra_cfg_args) --cfg compiler-build-identity --cfg embedded-stdlib-tlci --stdlib-root "$BOOTSTRAP_COMPILER_ROOT" --opt-level 2 --no-prebuilt-stdlib
    bootstrap_step stage4 link assemble_compiler_output_and_link "$STAGE3_BIN" "stage4" "$STAGE4_ASM" "$STAGE4_OBJ" "$STAGE4_BIN"
}

# The converged compiler: the fixpoint compare decides the binary every
# downstream gate runs, and the two path files hand it over. The embedded-stdlib
# images stay here: each one is the include-bin input of the next self-host
# compile (src/compiler_embedded_stdlib_tlci_payload.tl), so the payload a stage
# embeds is the one its predecessor built.
BOOTSTRAP_DEFER_FINAL_MUTATION_IMAGE=0

bootstrap_stage3_compile() {
    bootstrap_step stage2 compile run_bootstrap_compile_only "stage2 -> stage3.s" "$STAGE2_BIN" compile "$BOOTSTRAP_SRC_ABS" -o "$STAGE3_ASM" --target "$BOOTSTRAP_TARGET" $(native_target_cfg_args) $(bootstrap_extra_cfg_args) --cfg compiler-build-identity --cfg embedded-stdlib-tlci --stdlib-root "$BOOTSTRAP_COMPILER_ROOT" --opt-level 2 --no-prebuilt-stdlib
}

bootstrap_stage3_join_bg() {
    bootstrap_join_bg "stage2 witness/smoke/image" "$_s2_aux_timing" "$_s2_aux_out" "$_s2_aux_err" || return $?
    bootstrap_join_sysroot
}

# The prebuilt stdlib sysroot every downstream gate finds beside the converged
# compiler. Stage2 is that compiler byte for byte whenever stage2.s ==
# stage3.s, so stage2 builds it while stage2 -> stage3.s compiles (the compile
# leaves 3 of 4 CI vCPUs idle). It goes to a private directory: a sysroot
# beside stage2 would change what every other stage2 command finds there. The
# builder tool embeds the shared embedded-stdlib image, which only the stage1
# image sync after stage2 -> stage3.s rewrites, so the build is joined before
# that sync. bootstrap_publish_sysroot keeps it only when the converged
# compiler and the image it embedded are unchanged, and otherwise builds it
# again with the converged compiler, so the result is always the converged
# compiler's sysroot in $WORKDIR/lib.
BOOTSTRAP_SYSROOT_TARGET=${TYPELISP_BOOTSTRAP_SYSROOT_TARGET:-}
BOOTSTRAP_SYSROOT_JOBS=${TYPELISP_BOOTSTRAP_SYSROOT_JOBS:-1}
BOOTSTRAP_SYSROOT_STAGE2_DIR="$WORKDIR/stage2-sysroot"
BOOTSTRAP_SYSROOT_STATUS=0
BOOTSTRAP_SYSROOT_IMAGE_KEY=

build_bootstrap_sysroot() {
    ci_timing_run bootstrap-sysroot sysroot \
        bootstrap_bg_run "$ROOT/scripts/build-stdlib-sysroot.sh" "$1" "$2" \
        --target "$BOOTSTRAP_SYSROOT_TARGET" --opt-level 2 --jobs "$BOOTSTRAP_SYSROOT_JOBS"
}

# The embedded-stdlib image files build-stdlib-sysroot.sh compiles into its
# builder tool.
bootstrap_sysroot_image_key() {
    for _bsik_name in stdlib.tlci stdlib.tlci.tlch source-hash.txt; do
        if [ -f "$ROOT/target/embedded-stdlib-tlci/$_bsik_name" ]; then
            sha256sum -b < "$ROOT/target/embedded-stdlib-tlci/$_bsik_name" || return $?
        else
            echo "missing $_bsik_name"
        fi
    done
}

bootstrap_start_sysroot() {
    [ -n "$BOOTSTRAP_SYSROOT_TARGET" ] || return 0
    BOOTSTRAP_SYSROOT_IMAGE_KEY=$(bootstrap_sysroot_image_key) || return $?
    _sys_timing="$WORKDIR/bg-stage2-sysroot.timing"
    _sys_out="$WORKDIR/bg-stage2-sysroot.stdout"
    _sys_err="$WORKDIR/bg-stage2-sysroot.stderr"
    : > "$_sys_timing"
    mkdir -p "$BOOTSTRAP_SYSROOT_STAGE2_DIR"
    (
        bootstrap_bg_install_traps
        if ci_timing_enabled; then
            TYPELISP_CI_TIMING_FILE=$_sys_timing
        fi
        build_bootstrap_sysroot "$STAGE2_BIN" "$BOOTSTRAP_SYSROOT_STAGE2_DIR"
    ) > "$_sys_out" 2> "$_sys_err" &
    BOOTSTRAP_SYSROOT_PID=$!
}

bootstrap_join_sysroot() {
    [ -n "$BOOTSTRAP_SYSROOT_PID" ] || return 0
    BOOTSTRAP_BG_PID=$BOOTSTRAP_SYSROOT_PID
    BOOTSTRAP_SYSROOT_PID=
    BOOTSTRAP_SYSROOT_STATUS=0
    bootstrap_join_bg "stage2 sysroot" "$_sys_timing" "$_sys_out" "$_sys_err" ||
        BOOTSTRAP_SYSROOT_STATUS=$?
}

bootstrap_publish_sysroot() {
    [ -n "$BOOTSTRAP_SYSROOT_TARGET" ] || return 0
    _bps_image_key=$(bootstrap_sysroot_image_key) || return $?
    if cmp -s "$STAGE2_BIN" "$BOOTSTRAP_COMPILER_BIN" &&
        [ "$_bps_image_key" = "$BOOTSTRAP_SYSROOT_IMAGE_KEY" ]; then
        [ "$BOOTSTRAP_SYSROOT_STATUS" -eq 0 ] || return "$BOOTSTRAP_SYSROOT_STATUS"
        mv "$BOOTSTRAP_SYSROOT_STAGE2_DIR/lib" "$WORKDIR/lib" || return $?
        rmdir "$BOOTSTRAP_SYSROOT_STAGE2_DIR" || return $?
        echo "[bootstrap] kept the stdlib sysroot stage2 built: $BOOTSTRAP_COMPILER_STAGE is byte-identical to stage2"
        return 0
    fi
    echo "[bootstrap] $BOOTSTRAP_COMPILER_STAGE or its embedded stdlib image differs from stage2's; rebuilding the stdlib sysroot"
    rm -rf "$BOOTSTRAP_SYSROOT_STAGE2_DIR" || return $?
    build_bootstrap_sysroot "$BOOTSTRAP_COMPILER_BIN" "$WORKDIR"
}

bootstrap_stage3_sync_image() {
    sync_bootstrap_embedded_dir "$1" "$2"
}

bootstrap_stage3_after_sync() {
    bootstrap_mutation_step stage2 snapshot \
        bootstrap_tlci_mutation_snapshot stage2 "$STAGE2_BIN"
}

bootstrap_stage3_route_receipt() (
    cd "$WORKDIR" || exit $?
    printf '%s\n' embedded-strict
    sha256sum -b -- "stage2$BIN_EXT" stage3.s
)

bootstrap_stage3_record() {
    record_bootstrap_compile "stage2 -> stage3.s" "$STAGE2_BIN" compile "$BOOTSTRAP_SRC_ABS" -o "$STAGE3_ASM" --target "$BOOTSTRAP_TARGET" $(native_target_cfg_args) $(bootstrap_extra_cfg_args) --cfg compiler-build-identity --cfg embedded-stdlib-tlci --stdlib-root "$BOOTSTRAP_COMPILER_ROOT" --opt-level 2 --no-prebuilt-stdlib || return $?
    if [ "$BOOTSTRAP_TLCI_MUTATION" -eq 0 ]; then
        bootstrap_stage3_route_receipt > "$WORKDIR/stage3-route.tmp" || return $?
        mv -f "$WORKDIR/stage3-route.tmp" "$WORKDIR/stage3-route"
    fi
}

bootstrap_compiler_phase() {
    echo "[bootstrap] stage0 -> stage1.s"
    bootstrap_step stage0 compile run_bootstrap_compile "stage0 -> stage1.s" "$COMPILER" compile "$BOOTSTRAP_SRC" -o "$STAGE1_ASM" --target "$BOOTSTRAP_TARGET" $(native_target_cfg_args) $(bootstrap_extra_cfg_args) --cfg compiler-build-identity --stdlib-root "$BOOTSTRAP_STDLIB_ROOT" --stdlib-root "$BOOTSTRAP_COMPILER_ROOT" --opt-level 2

    bootstrap_step stage1 link assemble_seed_output_and_link "$COMPILER" "stage1" "$STAGE1_ASM" "$STAGE1_OBJ" "$STAGE1_BIN"

    if [ "$BOOTSTRAP_SKIP_CLI_SMOKE" -eq 0 ]; then
        _s1_smoke_timing="$WORKDIR/bg-stage1-cli-smoke.timing"
        _s1_smoke_out="$WORKDIR/bg-stage1-cli-smoke.stdout"
        _s1_smoke_err="$WORKDIR/bg-stage1-cli-smoke.stderr"
        : > "$_s1_smoke_timing"
        (
            bootstrap_bg_install_traps
            if ci_timing_enabled; then
                TYPELISP_CI_TIMING_FILE=$_s1_smoke_timing
            fi
            bootstrap_step stage1 cli-smoke check_stage1_compile_cli
        ) > "$_s1_smoke_out" 2> "$_s1_smoke_err" &
        BOOTSTRAP_BG_PID=$!
    fi

    bootstrap_step stage1 image build_bootstrap_embedded_stdlib "$STAGE1_BIN"

    if [ "$BOOTSTRAP_SKIP_CLI_SMOKE" -eq 0 ]; then
        bootstrap_join_bg "stage1 cli-smoke" "$_s1_smoke_timing" "$_s1_smoke_out" "$_s1_smoke_err"
    fi

    # Stage1 snapshot and interpreted-source mutation witness only read the
    # freshly built stage1 image and source tree, so overlap them beside
    # stage1 -> stage2.s (one tiny check process beside one compiler build).
    if [ "$BOOTSTRAP_TLCI_MUTATION" -eq 1 ]; then
        _s1_mut_timing="$WORKDIR/bg-stage1-mutation.timing"
        _s1_mut_out="$WORKDIR/bg-stage1-mutation.stdout"
        _s1_mut_err="$WORKDIR/bg-stage1-mutation.stderr"
        : > "$_s1_mut_timing"
        (
            bootstrap_bg_install_traps
            if ci_timing_enabled; then
                TYPELISP_CI_TIMING_FILE=$_s1_mut_timing
            fi
            bootstrap_mutation_step stage1 snapshot \
                bootstrap_tlci_mutation_snapshot stage1 "$STAGE1_BIN"
            bootstrap_mutation_step stage1 witness bootstrap_tlci_mutation_source_route
        ) > "$_s1_mut_out" 2> "$_s1_mut_err" &
        BOOTSTRAP_BG_PID=$!
    fi

    echo "[bootstrap] stage1 -> stage2.s"
    bootstrap_step stage1 compile run_bootstrap_compile "stage1 -> stage2.s" "$STAGE1_BIN" compile "$BOOTSTRAP_SRC" -o "$STAGE2_ASM" --target "$BOOTSTRAP_TARGET" $(native_target_cfg_args) $(bootstrap_extra_cfg_args) --cfg compiler-build-identity --cfg embedded-stdlib-tlci --stdlib-root "$BOOTSTRAP_STDLIB_ROOT" --stdlib-root "$BOOTSTRAP_COMPILER_ROOT" --opt-level 2 --no-prebuilt-stdlib

    if [ "$BOOTSTRAP_TLCI_MUTATION" -eq 1 ]; then
        bootstrap_join_bg "stage1 mutation snapshot/witness" "$_s1_mut_timing" "$_s1_mut_out" "$_s1_mut_err"
    fi

    bootstrap_step stage2 link assemble_and_link_stage2

    # Overlap stage2 witness, CLI smoke, and the stage2 embedded-stdlib image
    # build (isolated workdir) concurrently with stage2 -> stage3.s (at most 2
    # concurrent compiler builds inside the 6,400 MiB gate budget). stage2 ->
    # stage3.s reads the untouched stage1 image; once both finish we verify
    # byte equality with stage2's image and recompile stage2 -> stage3.s if the
    # embedded image bytes ever changed, recording stage3 once for the final
    # stage3.s.
    _s2_img_dir="$WORKDIR/stage2-image-build"
    _s2_img_out="$_s2_img_dir/stdlib.tlci"
    mkdir -p "$_s2_img_dir"
    _s2_aux_timing="$WORKDIR/bg-stage2-aux.timing"
    _s2_aux_out="$WORKDIR/bg-stage2-aux.stdout"
    _s2_aux_err="$WORKDIR/bg-stage2-aux.stderr"
    : > "$_s2_aux_timing"
    (
        bootstrap_bg_install_traps
        if ci_timing_enabled; then
            TYPELISP_CI_TIMING_FILE=$_s2_aux_timing
        fi
        bootstrap_mutation_step stage2 witness bootstrap_tlci_mutation_native_route
        if [ "$BOOTSTRAP_SKIP_CLI_SMOKE" -eq 0 ]; then
            bootstrap_step stage2 cli-smoke check_stage2_embedded_stdlib
        fi
        bootstrap_step stage2 image build_bootstrap_stage2_image "$_s2_img_dir" "$_s2_img_out"
    ) > "$_s2_aux_out" 2> "$_s2_aux_err" &
    BOOTSTRAP_BG_PID=$!
    bootstrap_start_sysroot

    echo "[bootstrap] stage2 -> stage3.s"
    # stage2+ compile with the embedded stdlib (no stdlib root): the byte-equal
    # fixpoint against stage2.s (built from the on-disk stdlib) is the parity
    # gate for the embedded source payload and the native macro route.
    bootstrap_run_stage3_speculative "$_s2_img_dir" "$_s2_img_out"

    bootstrap_step stage3 link assemble_compiler_output_and_link "$STAGE2_BIN" "stage3" "$STAGE3_ASM" "$STAGE3_OBJ" "$STAGE3_BIN"

    bootstrap_resolve_fixpoint
    case "$BOOTSTRAP_COMPILER_STAGE" in
        stage3) bootstrap_step stage3 object-parity cmp "$STAGE2_OBJ" "$STAGE3_OBJ" || return $? ;;
        stage4) bootstrap_step stage4 object-parity cmp "$STAGE3_OBJ" "$STAGE4_OBJ" || return $? ;;
    esac
    echo "[bootstrap] converged objects are identical"
    if [ "$BOOTSTRAP_DEFER_FINAL_MUTATION_IMAGE" -eq 0 ]; then
        bootstrap_mutation_step "$BOOTSTRAP_COMPILER_STAGE" image \
            build_bootstrap_embedded_stdlib "$BOOTSTRAP_COMPILER_BIN"
        bootstrap_mutation_step "$BOOTSTRAP_COMPILER_STAGE" snapshot \
            bootstrap_tlci_mutation_snapshot \
            "$BOOTSTRAP_COMPILER_STAGE" "$BOOTSTRAP_COMPILER_BIN"
    fi

    bootstrap_publish_sysroot

    write_stage1_path
    publish_bootstrap_stage2_image
    write_bootstrap_compiler_path
}

# Confirm the strict compile's producer and output, including after a
# speculative recompile. The converged stage2.s already supplies the disk
# comparison. A stage4 fixpoint needs an independent disk compile by stage2.
bootstrap_verify_stage3_route() {
    _bs3_receipt=$(bootstrap_stage3_route_receipt) || return $?
    if ! printf '%s\n' "$_bs3_receipt" | cmp -s - "$WORKDIR/stage3-route"; then
        echo "bootstrap parity requires a matching strict embedded stage3 route receipt" >&2
        return 1
    fi
}

# Reproduce the restored slim stage3 fixpoint on this runner: verify the
# carried stage2 embedded stdlib image against its sealed producer digest,
# recompile stage3.s with the transported stage2 (with the stage2 image it
# embeds), assemble and link stage3 with this runner's toolchain, and require
# the assembly, object, binary and route receipt to match the producer's sealed
# digests byte for byte. Copy verified outputs into stage2.s, stage2's object
# path and embedded-stdlib-tlci/stdlib.tlci so downstream gates and parity see
# an identical workdir. Any difference fails; the lane never falls back to
# trusting the transported compiler.
bootstrap_transported_proof() {
    bootstrap_require_isolated_workdir || return $?
    _btp_sealed="$WORKDIR/transported-sealed-outputs.sha256"
    if [ -e "$STAGE4_ASM" ] || [ -L "$STAGE4_ASM" ] || [ ! -f "$_btp_sealed" ] || [ ! -f "$WORKDIR/stage3-route" ]; then
        echo "a transported bootstrap must carry sealed stage3 digests and route receipt" >&2
        return 1
    fi
    _btp_conv="stage3$BIN_EXT"
    _btp_obj_rel="stage3-object/compiler.$OBJ_EXT"
    if [ "$HOST_OS" = windows ]; then
        _btp_obj_rel="stage3.$OBJ_EXT"
    fi
    _btp_parsed=$(LC_ALL=C awk -v conv="bootstrap-fixpoint/$_btp_conv" \
        -v obj="bootstrap-fixpoint/$_btp_obj_rel" '
        BEGIN {
            exp_path[1] = conv
            exp_path[2] = obj
            exp_path[3] = "bootstrap-fixpoint/stage3.s"
            exp_path[4] = "embedded-stdlib-tlci/stdlib.tlci"
        }
        {
            h = substr($0, 1, 64)
            m = substr($0, 65, 2)
            p = substr($0, 67)
            if (NR > 4 || length(h) != 64 || h ~ /[^0-9a-f]/ || m != "  " || p != exp_path[NR]) {
                bad = 1
                exit 1
            }
            hashes[NR] = h
        }
        END {
            if (bad || NR != 4) exit 1
            printf "%s %s %s %s\n", hashes[1], hashes[2], hashes[3], hashes[4]
        }
    ' "$_btp_sealed") || {
        echo "transported bootstrap sealed digests file is malformed" >&2
        return 1
    }
    # shellcheck disable=SC2086
    set -- $_btp_parsed
    _btp_sealed_bin=$1 _btp_sealed_obj=$2 _btp_sealed_asm=$3 _btp_sealed_tlci=$4

    _btp_s2_tlci="$WORKDIR/stage2-embedded-stdlib/stdlib.tlci"
    if [ ! -f "$_btp_s2_tlci" ]; then
        echo "transported bootstrap is missing stage2-embedded-stdlib/stdlib.tlci" >&2
        return 1
    fi
    _btp_actual_tlci=$(sha256sum < "$_btp_s2_tlci" | cut -c 1-64)
    if [ "$_btp_actual_tlci" != "$_btp_sealed_tlci" ]; then
        echo "transported embedded-stdlib-tlci/stdlib.tlci differs from producer's sealed digest" >&2
        return 1
    fi
    mkdir -p "$BOOTSTRAP_EMBEDDED_WORKDIR" || return 1
    cp -p "$_btp_s2_tlci" "$BOOTSTRAP_EMBEDDED_IMAGE" || return 1

    _btp_dir="$WORKDIR/transported"
    rm -rf "$_btp_dir"
    mkdir -p "$_btp_dir"
    mv "$WORKDIR/stage3-route" "$_btp_dir/stage3-route" || return 1
    rm -f "$STAGE2_ASM" "$STAGE3_ASM" "$STAGE2_OBJ" "$STAGE3_OBJ" "$STAGE3_BIN"

    echo "[bootstrap] transported stage2 -> stage3.s on this runner"
    bootstrap_stage3_compile || return $?
    bootstrap_step stage3 link assemble_compiler_output_and_link "$STAGE2_BIN" "stage3" "$STAGE3_ASM" "$STAGE3_OBJ" "$STAGE3_BIN" || return $?
    bootstrap_stage3_record || return $?

    _btp_actual=$(sha256sum -- "$STAGE3_BIN" "$STAGE3_OBJ" "$STAGE3_ASM" | LC_ALL=C awk '
        {
            h = substr($0, 1, 64)
            if (length(h) != 64 || h ~ /[^0-9a-f]/) { bad = 1; exit 1 }
            out = (NR == 1 ? h : out " " h)
        }
        END { if (bad || NR != 3) exit 1; print out }
    ') || return 1
    # shellcheck disable=SC2086
    set -- $_btp_actual
    _btp_actual_bin=$1 _btp_actual_obj=$2 _btp_actual_asm=$3

    if [ "$_btp_actual_asm" != "$_btp_sealed_asm" ]; then
        echo "transported stage3.s differs from producer's sealed digest (a determinism defect or runner toolchain skew)" >&2
        return 1
    fi
    if [ "$_btp_actual_obj" != "$_btp_sealed_obj" ]; then
        echo "transported $_btp_obj_rel differs from producer's sealed digest (a determinism defect or runner toolchain skew)" >&2
        return 1
    fi
    if [ "$_btp_actual_bin" != "$_btp_sealed_bin" ]; then
        echo "transported $_btp_conv differs from producer's sealed digest (a determinism defect or runner toolchain skew)" >&2
        return 1
    fi
    if ! cmp -s "$_btp_dir/stage3-route" "$WORKDIR/stage3-route"; then
        echo "transported stage3-route differs from this runner's rebuild (a determinism defect or runner toolchain skew)" >&2
        return 1
    fi

    cp -p "$STAGE3_ASM" "$STAGE2_ASM" || return 1
    mkdir -p "$(dirname -- "$STAGE2_OBJ")" || return 1
    cp -p "$STAGE3_OBJ" "$STAGE2_OBJ" || return 1
    bootstrap_step stage3 object-parity cmp "$STAGE2_OBJ" "$STAGE3_OBJ" || return $?
    rm -rf "$_btp_dir" "$_btp_sealed"
    echo "[bootstrap] transported stage3 fixpoint reproduced byte for byte on this runner"
}

bootstrap_disk_parity() {
    _bdp_asm="$WORKDIR/stage3-disk.s"
    run_with_heartbeat "stage2 disk parity" env -u TYPELISP_STDLIB_ROOT TYPELISP_SYSROOT=none TYPELISP_REMAP_PATH_PREFIX="$BOOTSTRAP_REMAP_PATH_PREFIX" "$STAGE2_BIN" compile "$BOOTSTRAP_SRC_ABS" -o "$_bdp_asm" --target "$BOOTSTRAP_TARGET" $(native_target_cfg_args) --cfg compiler-build-identity --cfg embedded-stdlib-tlci --stdlib-root "$BOOTSTRAP_COMPILER_ROOT" --opt-level 2 --no-prebuilt-stdlib
    if ! cmp -s "$STAGE3_ASM" "$_bdp_asm"; then
        echo "disk-provenance stage2 output differs from stage3.s" >&2
        return 1
    fi
}

bootstrap_parity_phase() {
    bootstrap_require_isolated_workdir || return $?
    if [ "$BOOTSTRAP_TLCI_MUTATION" -eq 0 ]; then
        bootstrap_step stage2 parity bootstrap_strict_parity
        return $?
    fi
    bootstrap_require_parity_inputs
    echo "[bootstrap] stage2 embedded-provenance parity"
    EMBEDDED_PARITY_ASM="$WORKDIR/stage3-embedded.s"
    bootstrap_step stage2 parity run_with_heartbeat "stage2 embedded parity" env -u TYPELISP_STDLIB_ROOT -C "$WORKDIR" TYPELISP_SYSROOT=none TYPELISP_REMAP_PATH_PREFIX="$BOOTSTRAP_REMAP_PATH_PREFIX" "$STAGE2_BIN" compile "$BOOTSTRAP_SRC_ABS" -o "$EMBEDDED_PARITY_ASM" --target "$BOOTSTRAP_TARGET" $(native_target_cfg_args) $(bootstrap_extra_cfg_args) --cfg compiler-build-identity --cfg embedded-stdlib-tlci --stdlib-root "$BOOTSTRAP_COMPILER_ROOT" --opt-level 2 --no-prebuilt-stdlib
    if ! cmp -s "$STAGE3_ASM" "$EMBEDDED_PARITY_ASM"; then
        echo "embedded-provenance stage2 output differs from stage3.s" >&2
        exit 1
    fi
    echo "[bootstrap] embedded-provenance output matches stage3.s"
}

bootstrap_require_parity_inputs() {
    if [ -e "$STAGE4_ASM" ] || [ -L "$STAGE4_ASM" ]; then
        if ! cmp -s "$STAGE3_ASM" "$STAGE4_ASM"; then
            bootstrap_report_stage3_stage4_mismatch
            return 1
        fi
    elif ! cmp -s "$STAGE2_ASM" "$STAGE3_ASM"; then
        echo "bootstrap parity requires matching stage2.s and stage3.s or a proven stage4" >&2
        return 1
    fi
    if ! "$STAGE2_BIN" inspect embedded:stdlib.tlci >/dev/null; then
        echo "bootstrap parity requires a readable embedded stdlib TLCI in stage2" >&2
        return 1
    fi
}

bootstrap_strict_parity() {
    bootstrap_require_parity_inputs
    bootstrap_verify_stage3_route
    if [ -e "$STAGE4_ASM" ] || [ -L "$STAGE4_ASM" ]; then
        bootstrap_disk_parity
    elif ! cmp -s "$STAGE2_OBJ" "$STAGE3_OBJ"; then
        echo "bootstrap parity requires matching stage2 and stage3 objects" >&2
        return 1
    fi
    echo "[bootstrap] embedded-provenance output matches stage3.s"
}

case "$BOOTSTRAP_PHASE" in
    compiler) bootstrap_compiler_phase ;;
    parity) bootstrap_parity_phase ;;
    transported) bootstrap_step stage3 transported-proof bootstrap_transported_proof ;;
    *)
        if [ "$BOOTSTRAP_TLCI_MUTATION" -eq 1 ]; then
            BOOTSTRAP_DEFER_FINAL_MUTATION_IMAGE=1
        fi
        bootstrap_compiler_phase
        if [ "$BOOTSTRAP_DEFER_FINAL_MUTATION_IMAGE" -eq 1 ]; then
            _sfinal_img_dir="$WORKDIR/$BOOTSTRAP_COMPILER_STAGE-image-build"
            _sfinal_img_out="$_sfinal_img_dir/stdlib.tlci"
            mkdir -p "$_sfinal_img_dir"
            _sfinal_timing="$WORKDIR/bg-$BOOTSTRAP_COMPILER_STAGE-mutation-image.timing"
            _sfinal_out="$WORKDIR/bg-$BOOTSTRAP_COMPILER_STAGE-mutation-image.stdout"
            _sfinal_err="$WORKDIR/bg-$BOOTSTRAP_COMPILER_STAGE-mutation-image.stderr"
            : > "$_sfinal_timing"
            (
                bootstrap_bg_install_traps
                if ci_timing_enabled; then
                    TYPELISP_CI_TIMING_FILE=$_sfinal_timing
                fi
                bootstrap_mutation_step "$BOOTSTRAP_COMPILER_STAGE" image \
                    build_bootstrap_embedded_stdlib "$BOOTSTRAP_COMPILER_BIN" \
                    "$_sfinal_img_dir" "$_sfinal_img_out"
                bootstrap_mutation_step "$BOOTSTRAP_COMPILER_STAGE" snapshot \
                    bootstrap_tlci_mutation_snapshot \
                    "$BOOTSTRAP_COMPILER_STAGE" "$BOOTSTRAP_COMPILER_BIN" \
                    "$_sfinal_img_dir" "$_sfinal_img_out"
            ) > "$_sfinal_out" 2> "$_sfinal_err" &
            BOOTSTRAP_BG_PID=$!
            bootstrap_parity_phase
            bootstrap_join_bg "$BOOTSTRAP_COMPILER_STAGE mutation image/snapshot" \
                "$_sfinal_timing" "$_sfinal_out" "$_sfinal_err"
            sync_bootstrap_embedded_dir "$_sfinal_img_dir" "$_sfinal_img_out"
        else
            bootstrap_parity_phase
        fi
        ;;
esac
echo "bootstrap fixpoint check passed"
