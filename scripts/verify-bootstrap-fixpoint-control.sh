#!/usr/bin/env sh
set -eu

# Fast control-flow coverage for the adaptive bootstrap fixpoint gate.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

. "$ROOT/scripts/lib-bootstrap-fixpoint-control.sh"
. "$ROOT/scripts/lib-ci-compiler-artifact.sh"

WORKDIR="$ROOT/target/bootstrap-fixpoint-control-test"
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"

STAGE2_ASM="$WORKDIR/stage2.s"
STAGE3_ASM="$WORKDIR/stage3.s"
STAGE3_BIN="$WORKDIR/stage3"
STAGE4_ASM="$WORKDIR/stage4.s"
STAGE4_BIN="$WORKDIR/stage4"
STAGE4_SOURCE="$WORKDIR/stage4-source.s"
STAGE4_BUILD_MARKER="$WORKDIR/stage4-built"

bootstrap_build_stage4() {
    cp "$STAGE4_SOURCE" "$STAGE4_ASM"
    : > "$STAGE4_BIN"
    : > "$STAGE4_BUILD_MARKER"
}

assert_equal() {
    expected=$1
    actual=$2
    label=$3
    if [ "$actual" != "$expected" ]; then
        echo "$label: expected '$expected', got '$actual'" >&2
        exit 1
    fi
}

printf 'converged\n' > "$STAGE2_ASM"
cp "$STAGE2_ASM" "$STAGE3_ASM"
: > "$STAGE3_BIN"
printf 'must not be built\n' > "$STAGE4_SOURCE"
bootstrap_resolve_fixpoint
assert_equal stage3 "$BOOTSTRAP_COMPILER_STAGE" "early fixpoint stage"
assert_equal "$STAGE3_BIN" "$BOOTSTRAP_COMPILER_BIN" "early fixpoint compiler"
if [ -e "$STAGE4_BUILD_MARKER" ] || [ -e "$STAGE4_ASM" ]; then
    echo "early fixpoint unexpectedly built stage4" >&2
    exit 1
fi

printf 'not converged\n' > "$STAGE2_ASM"
printf 'converged\n' > "$STAGE3_ASM"
cp "$STAGE3_ASM" "$STAGE4_SOURCE"
bootstrap_resolve_fixpoint
assert_equal stage4 "$BOOTSTRAP_COMPILER_STAGE" "fallback fixpoint stage"
assert_equal "$STAGE4_BIN" "$BOOTSTRAP_COMPILER_BIN" "fallback fixpoint compiler"
if [ ! -e "$STAGE4_BUILD_MARKER" ] || ! cmp -s "$STAGE3_ASM" "$STAGE4_ASM"; then
    echo "fallback fixpoint did not build and prove stage4" >&2
    exit 1
fi

ROUTE_LOG="$WORKDIR/tlci-mutation-route.log"
IDENTITY=stdlib.core_macros/when
printf '%s\n' \
    "tlci-bootstrap-mutation-route|identity=$IDENTITY|route=native|result=value" \
    > "$ROUTE_LOG"
bootstrap_tlci_require_route "$ROUTE_LOG" "$IDENTITY" native value
if bootstrap_tlci_require_route "$ROUTE_LOG" "$IDENTITY" source interpreted \
    2>/dev/null; then
    echo "tlci mutation route control accepted the wrong route" >&2
    exit 1
fi
printf '%s\n' \
    "tlci-bootstrap-mutation-route|identity=$IDENTITY|route=source|result=interpreted" \
    >> "$ROUTE_LOG"
if bootstrap_tlci_require_route "$ROUTE_LOG" "$IDENTITY" native value \
    2>/dev/null; then
    echo "tlci mutation route control accepted contradictory routes" >&2
    exit 1
fi

printf 'payload-a\n' > "$WORKDIR/payload-a"
cp "$WORKDIR/payload-a" "$WORKDIR/payload-b"
bootstrap_tlci_require_same_artifact \
    "$WORKDIR/payload-a" "$WORKDIR/payload-b" payload
printf 'payload-b\n' > "$WORKDIR/payload-b"
if bootstrap_tlci_require_same_artifact \
    "$WORKDIR/payload-a" "$WORKDIR/payload-b" payload 2>/dev/null; then
    echo "tlci mutation payload control accepted different artifacts" >&2
    exit 1
fi

bootstrap_tlci_require_identity abc abc producer
if bootstrap_tlci_require_identity stale current producer 2>/dev/null; then
    echo "tlci mutation provenance control accepted a stale identity" >&2
    exit 1
fi

# Verify speculative stage2 -> stage3.s overlap records stage3 once against the
# final stage3.s hash whether or not the stage2 embedded stdlib image changed.
STAGE3_REPO="$WORKDIR/stage3-record-repo"
mkdir -p "$STAGE3_REPO/src" "$STAGE3_REPO/target/bootstrap-fixpoint"
printf '(define (main) : i64 42)\n' > "$STAGE3_REPO/src/main.tl"
git init -q "$STAGE3_REPO"
git -C "$STAGE3_REPO" add src/main.tl
git -C "$STAGE3_REPO" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm fixture
STAGE3_REPO=$(CDPATH= cd -- "$STAGE3_REPO" && pwd -P)
STAGE3_COMMIT=$(git -C "$STAGE3_REPO" rev-parse HEAD)
STAGE3_TREE=$(git -C "$STAGE3_REPO" rev-parse 'HEAD^{tree}')
STAGE3_FAKE_STAGE2="$STAGE3_REPO/target/bootstrap-fixpoint/stage2"
STAGE3_FAKE_ASM="$STAGE3_REPO/target/bootstrap-fixpoint/stage3.s"
cat > "$STAGE3_FAKE_STAGE2" <<EOF
#!/usr/bin/env sh
case "\$1" in
  --version) printf '%s\\n' 'typelisp $STAGE3_COMMIT built unknown' ;;
  --producer-identity) printf '%s\\n' '$STAGE3_TREE' ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$STAGE3_FAKE_STAGE2"

run_stage3_speculative_case() {
    _case_name=$1
    _case_s2_tlch=$2
    _case_s2_hash=$3
    _case_want_compiles=$4

    BOOTSTRAP_EMBEDDED_WORKDIR="$STAGE3_REPO/target/embedded-s1-$_case_name"
    BOOTSTRAP_EMBEDDED_IMAGE="$BOOTSTRAP_EMBEDDED_WORKDIR/stdlib.tlci"
    _case_s2_dir="$STAGE3_REPO/target/embedded-s2-$_case_name"
    _case_s2_img="$_case_s2_dir/stdlib.tlci"
    _case_env="$STAGE3_REPO/target/envelope-$_case_name"
    mkdir -p "$BOOTSTRAP_EMBEDDED_WORKDIR" "$_case_s2_dir" "$_case_env/draft"

    printf 'stage1-image\n' > "$BOOTSTRAP_EMBEDDED_IMAGE"
    printf 'stage1-tlch\n' > "$BOOTSTRAP_EMBEDDED_IMAGE.tlch"
    printf 'hash-a\n' > "$BOOTSTRAP_EMBEDDED_WORKDIR/source-hash.txt"

    printf 'stage2-image-%s\n' "$_case_name" > "$_case_s2_img"
    printf '%s\n' "$_case_s2_tlch" > "$_case_s2_img.tlch"
    printf '%s\n' "$_case_s2_hash" > "$_case_s2_dir/source-hash.txt"

    env -u GITHUB_ACTIONS -u TYPELISP_CI_LANE sh -c '
        set -eu
        ROOT=$1
        . "$ROOT/scripts/lib-ci-compiler-artifact.sh"
        CICA_ROOT=$2
        CICA_HOST=linux
        cica_context local
    ' _ "$ROOT" "$STAGE3_REPO" > "$_case_env/draft/context.json"

    rm -f "$STAGE3_FAKE_ASM"
    STAGE3_COMPILE_COUNT=0
    STAGE3_RECORD_COUNT=0
    STAGE3_JOINED=0
    STAGE3_AFTER_SYNC=0
    STAGE3_FIRST_SHA=

    bootstrap_stage3_compile() {
        STAGE3_COMPILE_COUNT=$((STAGE3_COMPILE_COUNT + 1))
        printf 'asm|image=%s|source=%s|pass=%s\n' \
            "$(cat "$BOOTSTRAP_EMBEDDED_IMAGE")" \
            "$(cat "$BOOTSTRAP_EMBEDDED_WORKDIR/source-hash.txt")" \
            "$STAGE3_COMPILE_COUNT" > "$STAGE3_FAKE_ASM"
        if [ "$STAGE3_COMPILE_COUNT" -eq 1 ]; then
            STAGE3_FIRST_SHA=$(ci_compiler_artifact_sha256_file "$STAGE3_FAKE_ASM")
        fi
    }
    bootstrap_stage3_join_bg() {
        STAGE3_JOINED=1
    }
    bootstrap_stage3_sync_image() {
        cp "$2" "$BOOTSTRAP_EMBEDDED_IMAGE"
        cp "$2.tlch" "$BOOTSTRAP_EMBEDDED_IMAGE.tlch"
        cp "$1/source-hash.txt" "$BOOTSTRAP_EMBEDDED_WORKDIR/source-hash.txt"
    }
    bootstrap_stage3_after_sync() {
        STAGE3_AFTER_SYNC=1
    }
    bootstrap_stage3_record() {
        STAGE3_RECORD_COUNT=$((STAGE3_RECORD_COUNT + 1))
        env -u GITHUB_ACTIONS -u TYPELISP_CI_LANE \
            "$ROOT/scripts/ci-compiler-artifact.sh" record "$STAGE3_REPO" \
            "$_case_env" linux stage3 \
            "$STAGE3_FAKE_STAGE2" compile src/main.tl -o "$STAGE3_FAKE_ASM" \
            --target linux-x86_64 --opt-level 2 --no-prebuilt-stdlib
    }

    bootstrap_run_stage3_speculative "$_case_s2_dir" "$_case_s2_img"

    assert_equal "$_case_want_compiles" "$STAGE3_COMPILE_COUNT" "$_case_name stage3 compile count"
    assert_equal 1 "$STAGE3_RECORD_COUNT" "$_case_name stage3 record count"
    assert_equal 1 "$STAGE3_JOINED" "$_case_name stage3 bg join"
    assert_equal 1 "$STAGE3_AFTER_SYNC" "$_case_name stage3 after sync"

    _case_record="$_case_env/draft/records/stage3.json"
    [ -f "$_case_record" ] || {
        echo "$_case_name missing stage3 record: $_case_record" >&2
        exit 1
    }
    _case_final_sha=$(ci_compiler_artifact_sha256_file "$STAGE3_FAKE_ASM")
    _case_recorded_sha=$(cica_jq -r .compiled_output.sha256 "$_case_record")
    assert_equal "$_case_final_sha" "$_case_recorded_sha" "$_case_name recorded stage3.s sha256"
    if [ "$_case_want_compiles" -eq 2 ] && [ "$_case_recorded_sha" = "$STAGE3_FIRST_SHA" ]; then
        echo "$_case_name recorded stale speculative stage3.s hash instead of recompiled output" >&2
        exit 1
    fi
    if env -u GITHUB_ACTIONS -u TYPELISP_CI_LANE \
        "$ROOT/scripts/ci-compiler-artifact.sh" record "$STAGE3_REPO" \
        "$_case_env" linux stage3 \
        "$STAGE3_FAKE_STAGE2" compile src/main.tl -o "$STAGE3_FAKE_ASM" \
        --target linux-x86_64 --opt-level 2 --no-prebuilt-stdlib 2>"$WORKDIR/dup-$_case_name.stderr"; then
        echo "$_case_name unexpectedly allowed a duplicate stage3 record" >&2
        exit 1
    fi
    grep -qF 'duplicate producer record' "$WORKDIR/dup-$_case_name.stderr" || {
        echo "$_case_name duplicate guard stderr mismatch:" >&2
        cat "$WORKDIR/dup-$_case_name.stderr" >&2
        exit 1
    }
}

run_stage3_speculative_case unchanged stage1-tlch hash-a 1
run_stage3_speculative_case changed-tlch stage2-tlch-mutated hash-a 2
run_stage3_speculative_case changed-source-hash stage1-tlch hash-b 2

echo "bootstrap adaptive fixpoint control-flow tests passed"
