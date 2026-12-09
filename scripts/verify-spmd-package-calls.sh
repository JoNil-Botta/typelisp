#!/usr/bin/env sh
set -eu

# Build a producer and consumer as separate packages, then prove that the
# consumer selected TLCI-described private SPMD entry points and linked them
# from the producer archive instead of regenerating helper bodies locally.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

. "$ROOT/scripts/lib-linux-entry.sh"

HOST_OS=linux
EXE_SUFFIX=
ARCHIVE_PREFIX=lib
ARCHIVE_SUFFIX=.a
OBJECT_SUFFIX=.o
UNDEFINED_SYMBOLS='nm -u'
RELOCATIONS='readelf -rW'
CALL_RELOCATION=R_X86_64_PLT32
case "$(uname -s)" in
    Linux*) ;;
    MINGW* | MSYS* | CYGWIN*)
        HOST_OS=windows
        EXE_SUFFIX=.exe
        ARCHIVE_PREFIX=
        ARCHIVE_SUFFIX=.lib
        OBJECT_SUFFIX=.obj
        UNDEFINED_SYMBOLS='llvm-nm -u'
        RELOCATIONS='llvm-readobj --relocations'
        CALL_RELOCATION=IMAGE_REL_AMD64_REL32
        ;;
    *)
        echo "spmd package-call verification is unsupported on this host" >&2
        exit 1
        ;;
esac

GATE_FAIL_PREFIX='spmd-package-calls: '
. "$ROOT/scripts/lib-gate.sh"
for tool in "${UNDEFINED_SYMBOLS%% *}" "${RELOCATIONS%% *}"; do
    command -v "$tool" >/dev/null 2>&1 || fail "consumer object inspection requires $tool"
done
gate_compiler
gate_require_compiler
. "$ROOT/scripts/lib-simd-execution.sh"
simd_execution_init

PRODUCER="$ROOT/tests/spmd/package_callable"
CONSUMER="$ROOT/tests/spmd/package_consumer"
PROFILE=release
PRODUCER_TARGET="$PRODUCER/target/$PROFILE"
CONSUMER_TARGET="$CONSUMER/target/$PROFILE"
PRODUCER_ASM="$PRODUCER_TARGET/spmd_fixture.s"
PRODUCER_ARCHIVE="$PRODUCER_TARGET/${ARCHIVE_PREFIX}spmd_fixture$ARCHIVE_SUFFIX"
PRODUCER_TLCI="$PRODUCER_TARGET/spmd_fixture.tlci"
CONSUMER_ASM="$CONSUMER_TARGET/spmd_consumer.s"
CONSUMER_OBJ="$CONSUMER_TARGET/spmd_consumer$OBJECT_SUFFIX"
CONSUMER_BIN="$CONSUMER_TARGET/spmd_consumer$EXE_SUFFIX"
# The archive export escapes the producer path and qualified declaration.
ORDINARY_SINE_SYMBOL=_tl___tl_package_spmd_5ffixture_2fsrc_2flib_2etl_3a_3aspmd_5ffixture_2fordinary_2dsine

run_consumer() {
    mode=$1
    simd_execution_record spmd-package-consumer "$mode"
    set +e
    simd_execute "$mode" "$CONSUMER_BIN"
    code=$?
    set -e
    [ "$code" -eq 42 ] || fail "$mode consumer exited $code, expected 42"
}

verify_mode() {
    mode=$1
    execute=$2
    rm -rf "$PRODUCER/target" "$CONSUMER/target"

    "$COMPILER" build \
        --manifest-path "$CONSUMER/typelisp.pkg" \
        --profile "$PROFILE" \
        --backend-mode "$mode"

    [ -s "$PRODUCER_ASM" ] || fail "$mode producer assembly is missing"
    [ -s "$PRODUCER_ARCHIVE" ] || fail "$mode producer archive is missing"
    [ -s "$PRODUCER_TLCI" ] || fail "$mode producer TLCI is missing"
    [ -s "$CONSUMER_ASM" ] || fail "$mode consumer assembly is missing"
    [ -x "$CONSUMER_BIN" ] || fail "$mode consumer executable is missing"

    grep -E 'call[q]? .*_tl_.*spmd_pkg_' "$CONSUMER_ASM" >/dev/null \
        || fail "$mode consumer does not call an imported package helper"
    grep -Eq "^[[:space:]]*callq?[[:space:]]+$ORDINARY_SINE_SYMBOL[[:space:]]*$" "$CONSUMER_ASM" \
        || fail "$mode consumer does not call the ordinary archive function"
    grep -a -E 'spmd_pkg_' "$PRODUCER_ARCHIVE" >/dev/null \
        || fail "$mode producer archive does not define a package helper"
    if grep -E '^\.globl .*spmd_pkg_' "$CONSUMER_ASM" >/dev/null; then
        fail "$mode consumer regenerated a package helper locally"
    fi

    # Every helper the producer's TLCI catalogs, and the ordinary archive
    # function, stays undefined in the consumer object behind a call relocation.
    [ -s "$CONSUMER_OBJ" ] || fail "$mode consumer object is missing"
    $UNDEFINED_SYMBOLS "$CONSUMER_OBJ" | tr -d '\r' > "$CONSUMER_TARGET/undefined.txt"
    $RELOCATIONS "$CONSUMER_OBJ" | tr -d '\r' > "$CONSUMER_TARGET/relocations.txt"
    catalog=$(grep -ao '(symbol "[^"]*spmd_pkg_[^"]*")' "$PRODUCER_TLCI" | sed 's/^(symbol "//; s/")$//' | sort -u)
    [ -n "$catalog" ] || fail "$mode producer TLCI catalogs no package helper"
    for symbol in $catalog $ORDINARY_SINE_SYMBOL; do
        grep -Eq "^[[:space:]]*U[[:space:]]+$symbol\$" "$CONSUMER_TARGET/undefined.txt" \
            || fail "$mode consumer object does not leave $symbol undefined"
        grep -Eq "[[:space:]]$CALL_RELOCATION[[:space:]](.*[[:space:]])?$symbol([[:space:]]|\$)" "$CONSUMER_TARGET/relocations.txt" \
            || fail "$mode consumer object has no $CALL_RELOCATION relocation against $symbol"
    done

    if [ "$execute" = yes ]; then
        run_consumer "$mode"
        echo "spmd-package-calls: $mode build/link/run passed"
    else
        simd_execution_record spmd-package-consumer "$mode"
        echo "spmd-package-calls: $mode build/link passed; execution skipped"
    fi
}

# The forced-SDE duplicate run repeats only the AVX-512 route; scalar is the
# ordinary gate's native build, link and run.
if simd_mode_selected scalar; then
    verify_mode scalar yes
fi

if simd_execution_mode avx512; then
    AVX512_EXECUTE=yes
else
    AVX512_EXECUTE=no
fi
verify_mode avx512 "$AVX512_EXECUTE"
grep -E '(%zmm|%k[0-7])' "$CONSUMER_ASM" >/dev/null \
    || fail "avx512 consumer assembly has no vector/opmask operands"
if grep -E 'vpbroadcastd .*%ymm' "$PRODUCER_ASM" >/dev/null; then
    fail "avx512 uniform i64 package helper used a dword/ymm splat"
fi
for mnemonic in vpminsw vpminuw vpminsb vpminub; do
    grep -E "[[:space:]]$mnemonic[[:space:]]" "$PRODUCER_ASM" >/dev/null \
        || fail "avx512 producer assembly has no $mnemonic narrow uniform reduction"
done
grep -E 'vpsrldq \$1,' "$PRODUCER_ASM" >/dev/null \
    || fail "avx512 byte uniform reduction did not collapse the final byte pair"
simd_execution_summary spmd-package-calls
