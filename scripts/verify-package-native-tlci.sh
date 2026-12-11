#!/usr/bin/env sh
set -eu

# Execute package dependency Expr/Module/Decls macros from their admitted TLCI
# catalog, then force the same compiler job through source CTFE and require
# identical assembly/runtime behavior. A generated producer/consumer/runner
# pair then changes one macro result and verifies forced-source parity, native
# rebuild, same-process stale-image registry replacement, and deterministic
# restoration. The Decls route also emits an unsafe function: native and source
# consumers must both preserve its direct-call gate and reject effect-erasing
# function-value materialization. Another Decls macro splices the consumer's
# `in-arena` body into its output, so a scoped form crosses the declaration-output
# conversion on the native route too (#7918). The Module and Decls templates
# also carry a resource scope and an `in-arena` form themselves (#8547). The supplied compiler
# must carry compile-profile and dependency-tlci-verification.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

. "$ROOT/scripts/lib-native-link.sh"
native_link_detect_host

# Target-conditioned prefix declarations change how much source work the
# hydrated dependency surface bypasses.
case "$NL_HOST_OS" in
    windows) TRUSTED_PREFIX_SKIPPED=267 ;;
    *) TRUSTED_PREFIX_SKIPPED=262 ;;
esac

COMPILER=${1:-${TYPELISP_BIN:-}}
if [ -z "$COMPILER" ]; then
    echo "usage: $0 <profile dependency-tlci-verification compiler>" >&2
    exit 2
fi
case "$COMPILER" in
    /* | [A-Za-z]:[/\\]*) ;;
    *) COMPILER="$ROOT/$COMPILER" ;;
esac
[ -x "$COMPILER" ] || {
    echo "package native tlci compiler is not executable: $COMPILER" >&2
    exit 1
}

PRODUCER="$ROOT/tests/spmd/package_callable"
CONSUMER="$ROOT/tests/spmd/package_consumer"
PRODUCER_TARGET="$PRODUCER/target/dev"
CONSUMER_TARGET="$CONSUMER/target/dev"
PRODUCER_TLCI="$PRODUCER_TARGET/spmd_fixture.tlci"
CONSUMER_ASM="$CONSUMER_TARGET/spmd_consumer.s"
CONSUMER_BIN="$CONSUMER_TARGET/spmd_consumer$NL_BIN_EXT"
WORKDIR="$ROOT/target/package-native-tlci/$NL_HOST_OS"
UNSAFE_CONSUMER="$WORKDIR/package-unsafe-consumer"
NATIVE_OUT="$WORKDIR/native.out"
NATIVE_ERR="$WORKDIR/native.err"
SOURCE_OUT="$WORKDIR/source.out"
SOURCE_ERR="$WORKDIR/source.err"
INSPECT_OUT="$WORKDIR/inspect.out"
NATIVE_ASM="$WORKDIR/spmd_consumer.native.s"
UNSAFE_NATIVE_OUT="$WORKDIR/unsafe-native.out"
UNSAFE_NATIVE_ERR="$WORKDIR/unsafe-native.err"
UNSAFE_SOURCE_OUT="$WORKDIR/unsafe-source.out"
UNSAFE_SOURCE_ERR="$WORKDIR/unsafe-source.err"
UNSAFE_DIRECT_NATIVE_OUT="$WORKDIR/unsafe-direct-native.out"
UNSAFE_DIRECT_NATIVE_ERR="$WORKDIR/unsafe-direct-native.err"
UNSAFE_DIRECT_SOURCE_OUT="$WORKDIR/unsafe-direct-source.out"
UNSAFE_DIRECT_SOURCE_ERR="$WORKDIR/unsafe-direct-source.err"
CLEANUP_CONSUMER="$WORKDIR/package-cleanup-consumer"
TRANSITION="$WORKDIR/transition"
TRANSITION_PRODUCER="$TRANSITION/producer"
TRANSITION_CONSUMER="$TRANSITION/consumer"
TRANSITION_SOURCE="$TRANSITION_PRODUCER/src/lib.tl"
TRANSITION_MANIFEST="$TRANSITION_PRODUCER/typelisp.pkg"
TRANSITION_TLCI="$TRANSITION_PRODUCER/target/dev/rebuild_fixture.tlci"
TRANSITION_CONSUMER_ASM="$TRANSITION_CONSUMER/target/dev/rebuild_consumer.s"
TRANSITION_RUNNER_MANIFEST="$TRANSITION_CONSUMER/typelisp.pkg"
TRANSITION_BIN="$TRANSITION_CONSUMER/target/dev/rebuild_consumer$NL_BIN_EXT"
TRANSITION_HARNESS="$ROOT/tests/tlci/package_dependency_transition.tl"
OLD_SOURCE="$TRANSITION/producer.old.tl"
NEW_SOURCE="$TRANSITION/producer.new.tl"
OLD_IMAGE="$TRANSITION/rebuild_fixture.old.tlci"
NEW_IMAGE="$TRANSITION/rebuild_fixture.new.tlci"
SOURCE_CHANGED_CONSUMER_ASM="$TRANSITION/rebuild_consumer.source-changed.s"
TRANSITION_EVIDENCE="$TRANSITION/evidence.txt"

GATE_FAIL_PREFIX='[package-native-tlci] '
. "$ROOT/scripts/lib-gate.sh"

# Windows package emission may profile package lowering and side-assembly
# regeneration as separate jobs. Validate the first job that exercised a route;
# an expected-zero metric still fails if any job records a nonzero value.
profile_first_nonzero() {
    phase=$1
    file=$2
    awk -F '|' -v wanted="typecheck.macro.$phase" \
        '$1 == "compile-profile" && $2 == wanted && $3 != 0 && !found { \
            value = $3; found = 1 \
         } \
         END { print value + 0 }' "$file"
}

assert_profile_eq() {
    phase=$1
    wanted=$2
    file=$3
    actual=$(profile_first_nonzero "$phase" "$file")
    [ "$actual" -eq "$wanted" ] ||
        fail "$phase is $actual, expected $wanted"
}

run_consumer_42() {
    label=$1
    set +e
    "$CONSUMER_BIN" > "$WORKDIR/$label.program.out" \
        2> "$WORKDIR/$label.program.err"
    status=$?
    set -e
    [ "$status" -eq 42 ] || fail "$label consumer exited $status, expected 42"
    [ ! -s "$WORKDIR/$label.program.out" ] || fail "$label consumer wrote stdout"
    [ ! -s "$WORKDIR/$label.program.err" ] || fail "$label consumer wrote stderr"
}

expect_unsafe_value_rejection() {
    label=$1
    output=$2
    error=$3
    set +e
    "$COMPILER" build \
        --manifest-path "$UNSAFE_CONSUMER/typelisp.pkg" \
        --target "$NL_BOOTSTRAP_TARGET" \
        --backend-mode scalar \
        --opt-level 0 > "$output" 2> "$error"
    status=$?
    set -e
    [ "$status" -ne 0 ] || fail "$label unsafe-value consumer unexpectedly passed"
    grep -F "package-unsafe-answer is an unsafe callable and cannot be used as a plain function value" \
        "$error" >/dev/null || fail "$label unsafe-value diagnostic mismatch"
}

reset_unsafe_consumer_target() {
    case "$UNSAFE_CONSUMER/target" in
        "$WORKDIR"/package-unsafe-consumer/target) ;;
        *) fail "refusing unsafe unsafe-value consumer target cleanup" ;;
    esac
    rm -rf "$UNSAFE_CONSUMER/target"
}

write_unsafe_value_consumer() {
    cat > "$UNSAFE_CONSUMER/src/main.tl" <<'EOF'
(module spmd_unsafe_consumer)

(import stdlib.arena)
(import fixture.src.lib as fixture)

(fixture.package-decls)

(define (main) : i64
  (let
    [leaked : (-> i64 i64)
      (unsafe
        package-unsafe-answer)]
    (leaked 42)))
EOF
}

write_unsafe_direct_consumer() {
    cat > "$UNSAFE_CONSUMER/src/main.tl" <<'EOF'
(module spmd_unsafe_consumer)

(import stdlib.arena)
(import fixture.src.lib as fixture)

(fixture.package-decls)

(define (main) : i64
  (unsafe
    (package-unsafe-answer 42)))
EOF
}

expect_unsafe_direct_success() {
    label=$1
    output=$2
    error=$3
    set +e
    "$COMPILER" run \
        --manifest-path "$UNSAFE_CONSUMER/typelisp.pkg" \
        --target "$NL_BOOTSTRAP_TARGET" \
        --backend-mode scalar \
        --opt-level 0 > "$output" 2> "$error"
    status=$?
    set -e
    [ "$status" -eq 42 ] || {
        cat "$output" >&2
        cat "$error" >&2
        fail "$label unsafe direct-call consumer exited $status, expected 42"
    }
}

run_transition_value() {
    label=$1
    wanted=$2
    set +e
    "$TRANSITION_BIN" > "$TRANSITION/$label.program.out" \
        2> "$TRANSITION/$label.program.err"
    status=$?
    set -e
    [ "$status" -eq "$wanted" ] ||
        fail "$label transition consumer exited $status, expected $wanted"
    [ ! -s "$TRANSITION/$label.program.out" ] ||
        fail "$label transition consumer wrote stdout"
    [ ! -s "$TRANSITION/$label.program.err" ] ||
        fail "$label transition consumer wrote stderr"
}

reset_cleanup_consumer_target() {
    case "$CLEANUP_CONSUMER/target" in
        "$WORKDIR"/package-cleanup-consumer/target) ;;
        *) fail "refusing unsafe cleanup consumer target cleanup" ;;
    esac
    rm -rf "$CLEANUP_CONSUMER/target"
}

# A dependency Decls macro declares a struct, its type-level cleanup function
# and a helper. Before #10508 the field hook was never rooted and the output
# aborted lowering; the cleanup name was also unbound at the use site.
write_cleanup_helper_consumer() {
    cat > "$CLEANUP_CONSUMER/src/main.tl" <<'EOF'
(module spmd_cleanup_consumer)

(import fixture.src.lib as fixture)

(fixture.package-cleanup-decls)

(define (main) : i64
  (drop-package-cleanup (PackageCleanup 42))
  fixture.package-cleanup-total)
EOF
}

write_cleanup_visible_consumer() {
    cat > "$CLEANUP_CONSUMER/src/main.tl" <<'EOF'
(module spmd_cleanup_consumer)

(import fixture.src.lib as fixture)

(fixture.package-cleanup-decls)

(define (main) : i64
  (close-package-cleanup (PackageCleanup 42))
  fixture.package-cleanup-total)
EOF
}

# The helper consumer must run; the direct-call consumer is only checked,
# because a direct call to a type-level cleanup from a non-root module does
# not link yet (#10831).
expect_cleanup_consumer() {
    label=$1
    reset_cleanup_consumer_target
    write_cleanup_helper_consumer
    set +e
    "$COMPILER" run \
        --manifest-path "$CLEANUP_CONSUMER/typelisp.pkg" \
        --target "$NL_BOOTSTRAP_TARGET" \
        --backend-mode scalar \
        --opt-level 0 > "$WORKDIR/cleanup-$label.out" \
        2> "$WORKDIR/cleanup-$label.err"
    status=$?
    set -e
    [ "$status" -eq 42 ] || {
        cat "$WORKDIR/cleanup-$label.out" >&2
        cat "$WORKDIR/cleanup-$label.err" >&2
        fail "$label cleanup consumer exited $status, expected 42"
    }
    reset_cleanup_consumer_target
    write_cleanup_visible_consumer
    if ! "$COMPILER" check \
        --manifest-path "$CLEANUP_CONSUMER/typelisp.pkg" \
        --target "$NL_BOOTSTRAP_TARGET" > "$WORKDIR/cleanup-visible-$label.out" \
        2> "$WORKDIR/cleanup-visible-$label.err"; then
        cat "$WORKDIR/cleanup-visible-$label.out" >&2
        cat "$WORKDIR/cleanup-visible-$label.err" >&2
        fail "$label cleanup consumer could not name the declared cleanup"
    fi
}

inspect_field() {
    field=$1
    file=$2
    awk -F ': ' -v wanted="$field" '$1 == wanted { print $2; exit }' "$file"
}

case "$WORKDIR" in
    "$ROOT"/target/package-native-tlci/*) ;;
    *) fail "refusing unsafe workdir: $WORKDIR" ;;
esac
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"

mkdir -p \
    "$UNSAFE_CONSUMER/src" \
    "$CLEANUP_CONSUMER/src" \
    "$TRANSITION_PRODUCER/src" \
    "$TRANSITION_CONSUMER/src"
cat > "$UNSAFE_CONSUMER/typelisp.pkg" <<'EOF'
(package
  (name "spmd_unsafe_consumer")
  (version "0.1.0")
  (kind "bin")
  (dependencies
    (fixture "../../../../tests/spmd/package_callable")))
EOF
write_unsafe_value_consumer
cat > "$CLEANUP_CONSUMER/typelisp.pkg" <<'EOF'
(package
  (name "spmd_cleanup_consumer")
  (version "0.1.0")
  (kind "bin")
  (dependencies
    (fixture "../../../../tests/spmd/package_callable")))
EOF
cat > "$TRANSITION_MANIFEST" <<'EOF'
(package
  (name "rebuild_fixture")
  (version "1.0.0")
  (kind "lib"))
EOF
cat > "$OLD_SOURCE" <<'EOF'
(module fixture.src.lib)

(defmacro (package-answer) : i64
  `42)
EOF
cat > "$NEW_SOURCE" <<'EOF'
(module fixture.src.lib)

(defmacro (package-answer) : i64
  `43)
EOF
cp "$OLD_SOURCE" "$TRANSITION_SOURCE"
cat > "$TRANSITION_CONSUMER/typelisp.pkg" <<'EOF'
(package
  (name "rebuild_consumer")
  (version "1.0.0")
  (kind "bin")
  (dependencies
    (fixture "../producer")))
EOF
cat > "$TRANSITION_CONSUMER/src/main.tl" <<'EOF'
(module consumer.src.main)

(import fixture.src.lib as fixture)

(define (main) : i64
  (fixture.package-answer))
EOF

for target in "$PRODUCER/target" "$CONSUMER/target"; do
    case "$target" in
        "$ROOT"/tests/spmd/package_callable/target | \
        "$ROOT"/tests/spmd/package_consumer/target) ;;
        *) fail "refusing unsafe package target cleanup: $target" ;;
    esac
    rm -rf "$target"
done

TYPELISP_DEPENDENCY_TLCI_VERIFY=1
export TYPELISP_DEPENDENCY_TLCI_VERIFY
unset TYPELISP_DEPENDENCY_TLCI_FORCE_SOURCE || true

echo "[package-native-tlci] TLI multi-bundle unit tests"
"$COMPILER" test src/compiler_tli_hydrate_tests.tl \
    --stdlib-root src --stdlib-root stdlib

echo "[package-native-tlci] trusted native dependency build"
if ! "$COMPILER" build \
    --manifest-path "$CONSUMER/typelisp.pkg" \
    --target "$NL_BOOTSTRAP_TARGET" \
    --backend-mode scalar \
    --opt-level 0 > "$NATIVE_OUT" 2> "$NATIVE_ERR"; then
    cat "$NATIVE_OUT" >&2
    cat "$NATIVE_ERR" >&2
    fail "trusted native dependency build failed"
fi
[ -s "$PRODUCER_TLCI" ] || fail "producer TLCI is missing"
[ -s "$PRODUCER_TARGET/spmd_fixture.tli" ] || fail "producer TLI is missing"
[ -s "$CONSUMER_ASM" ] || fail "consumer assembly is missing"
[ -x "$CONSUMER_BIN" ] || fail "consumer executable is missing"
grep -F "dependency-tlci-verification|phase=prepared|requests=1|entries=1" \
    "$NATIVE_ERR" | grep -F "|metadata=0|code=1|" >/dev/null ||
    fail "consumer did not admit one code-bearing dependency catalog"
[ "$(grep -Fc 'dependency-tlci-verification|phase=runtime-finished|requests=-1|entries=1|' "$NATIVE_ERR")" -eq 1 ] ||
    fail "trusted dependency runtime observation is missing or duplicated"
grep -F "dependency-tlci-verification|phase=runtime-finished|requests=-1|entries=1" \
    "$NATIVE_ERR" |
    grep -F "|tli-active=1|tli-package-bundles=1|tli-hydrated-package-bundles=1|" |
    grep -F "|tli-package-hits=1|tli-force-source=0" \
    >/dev/null || fail "trusted dependency TLI route mismatch"

assert_profile_eq dependency_tlci_catalog_hits 11 "$NATIVE_ERR"
assert_profile_eq dependency_tlci_catalog_misses 0 "$NATIVE_ERR"
assert_profile_eq dependency_tlci_load_failures 0 "$NATIVE_ERR"
assert_profile_eq dependency_tlci_native_dispatches 9 "$NATIVE_ERR"
assert_profile_eq dependency_tlci_native_expr_results 3 "$NATIVE_ERR"
assert_profile_eq dependency_tlci_direct_expr_results 3 "$NATIVE_ERR"
assert_profile_eq dependency_tlci_native_module_results 1 "$NATIVE_ERR"
assert_profile_eq dependency_tlci_native_decls_results 3 "$NATIVE_ERR"
# The Decls route binds operands by name: package-first-decls has one and
# package-wrap-decl two.
assert_profile_eq dependency_tlci_parameter_name_lookups 3 "$NATIVE_ERR"
assert_profile_eq dependency_tlci_interpreted_fallbacks 4 "$NATIVE_ERR"
assert_profile_eq dependency_tlci_shell_learns 2 "$NATIVE_ERR"
assert_profile_eq dependency_tlci_shell_cache_hits 2 "$NATIVE_ERR"
assert_profile_eq dependency_tlci_direct_shell_env_folds 2 "$NATIVE_ERR"

if ! "$COMPILER" inspect "$PRODUCER_TLCI" > "$INSPECT_OUT" 2>/dev/null; then
    fail "producer TLCI inspect failed"
fi
grep -F "image-classification: code-bearing" "$INSPECT_OUT" >/dev/null ||
    fail "producer TLCI is not code-bearing"

cp "$CONSUMER_ASM" "$NATIVE_ASM"
run_consumer_42 native

echo "[package-native-tlci] trusted native unsafe-value rejection"
expect_unsafe_value_rejection native "$UNSAFE_NATIVE_OUT" "$UNSAFE_NATIVE_ERR"
grep -F "dependency-tlci-verification|phase=prepared|requests=1|entries=1" \
    "$UNSAFE_NATIVE_ERR" | grep -F "|unavailable=0|metadata=0|code=1|" >/dev/null ||
    fail "unsafe-value consumer did not admit the code-bearing dependency catalog"
assert_profile_eq dependency_tlci_native_decls_results 1 "$UNSAFE_NATIVE_ERR"

reset_unsafe_consumer_target
write_unsafe_direct_consumer
echo "[package-native-tlci] trusted native unsafe direct call"
expect_unsafe_direct_success \
    native \
    "$UNSAFE_DIRECT_NATIVE_OUT" \
    "$UNSAFE_DIRECT_NATIVE_ERR"
assert_profile_eq dependency_tlci_native_decls_results 1 "$UNSAFE_DIRECT_NATIVE_ERR"

echo "[package-native-tlci] trusted native cleanup declarations"
expect_cleanup_consumer native
assert_profile_eq dependency_tlci_native_decls_results 1 "$WORKDIR/cleanup-native.err"

case "$CONSUMER/target" in
    "$ROOT"/tests/spmd/package_consumer/target) ;;
    *) fail "refusing unsafe consumer target cleanup" ;;
esac
rm -rf "$CONSUMER/target"
TYPELISP_DEPENDENCY_TLCI_FORCE_SOURCE=1
export TYPELISP_DEPENDENCY_TLCI_FORCE_SOURCE

reset_unsafe_consumer_target
write_unsafe_value_consumer

echo "[package-native-tlci] forced-source unsafe-value rejection"
expect_unsafe_value_rejection source "$UNSAFE_SOURCE_OUT" "$UNSAFE_SOURCE_ERR"
assert_profile_eq dependency_tlci_native_decls_results 0 "$UNSAFE_SOURCE_ERR"
assert_profile_eq dependency_tlci_interpreted_fallbacks 1 "$UNSAFE_SOURCE_ERR"

reset_unsafe_consumer_target
write_unsafe_direct_consumer
echo "[package-native-tlci] forced-source unsafe direct call"
expect_unsafe_direct_success \
    source \
    "$UNSAFE_DIRECT_SOURCE_OUT" \
    "$UNSAFE_DIRECT_SOURCE_ERR"
assert_profile_eq dependency_tlci_native_decls_results 0 "$UNSAFE_DIRECT_SOURCE_ERR"
assert_profile_eq dependency_tlci_interpreted_fallbacks 1 "$UNSAFE_DIRECT_SOURCE_ERR"

echo "[package-native-tlci] forced-source cleanup declarations"
expect_cleanup_consumer source
assert_profile_eq dependency_tlci_native_decls_results 0 "$WORKDIR/cleanup-source.err"
assert_profile_eq dependency_tlci_interpreted_fallbacks 1 "$WORKDIR/cleanup-source.err"

echo "[package-native-tlci] forced-source dependency build"
if ! "$COMPILER" build \
    --manifest-path "$CONSUMER/typelisp.pkg" \
    --target "$NL_BOOTSTRAP_TARGET" \
    --backend-mode scalar \
    --opt-level 0 > "$SOURCE_OUT" 2> "$SOURCE_ERR"; then
    cat "$SOURCE_OUT" >&2
    cat "$SOURCE_ERR" >&2
    fail "forced-source dependency build failed"
fi
grep -F "dependency-tlci-verification|phase=prepared|requests=1|entries=1" \
    "$SOURCE_ERR" | grep -F "|unavailable=1|metadata=0|code=0|" >/dev/null ||
    fail "forced-source control did not stay on the consumer job"
[ "$(grep -Fc 'dependency-tlci-verification|phase=runtime-finished|requests=-1|entries=1|' "$SOURCE_ERR")" -eq 1 ] ||
    fail "forced-source dependency runtime observation is missing or duplicated"
grep -F "dependency-tlci-verification|phase=runtime-finished|requests=-1|entries=1" \
    "$SOURCE_ERR" |
    grep -F "|tli-package-bundles=0|tli-hydrated-package-bundles=0|" |
    grep -F "|tli-package-hits=0|tli-force-source=1" \
    >/dev/null || fail "forced-source dependency TLI route mismatch"
assert_profile_eq dependency_tlci_native_dispatches 0 "$SOURCE_ERR"
assert_profile_eq dependency_tlci_load_failures 11 "$SOURCE_ERR"
assert_profile_eq dependency_tlci_interpreted_fallbacks 11 "$SOURCE_ERR"

run_consumer_42 source

unset TYPELISP_DEPENDENCY_TLCI_FORCE_SOURCE || true

echo "[package-native-tlci] initial transition dependency build"
if ! "$COMPILER" build \
    --manifest-path "$TRANSITION_RUNNER_MANIFEST" \
    --target "$NL_BOOTSTRAP_TARGET" \
    --backend-mode scalar \
    --opt-level 0 > "$TRANSITION/old.out" 2> "$TRANSITION/old.err"; then
    cat "$TRANSITION/old.out" >&2
    cat "$TRANSITION/old.err" >&2
    fail "initial transition dependency build failed"
fi
[ -s "$TRANSITION_TLCI" ] || fail "initial transition TLCI is missing"
[ -x "$TRANSITION_BIN" ] || fail "initial transition executable is missing"
grep -F "dependency-tlci-verification|phase=prepared|requests=1|entries=1" \
    "$TRANSITION/old.err" | grep -F "|unavailable=0|metadata=0|code=1|" >/dev/null ||
    fail "initial transition dependency was not admitted as code-bearing"
assert_profile_eq dependency_tlci_catalog_hits 1 "$TRANSITION/old.err"
assert_profile_eq dependency_tlci_load_failures 0 "$TRANSITION/old.err"
assert_profile_eq dependency_tlci_native_dispatches 1 "$TRANSITION/old.err"
assert_profile_eq dependency_tlci_native_expr_results 1 "$TRANSITION/old.err"
assert_profile_eq dependency_tlci_direct_expr_results 1 "$TRANSITION/old.err"
assert_profile_eq dependency_tlci_interpreted_fallbacks 0 "$TRANSITION/old.err"
run_transition_value old 42

if ! "$COMPILER" inspect "$TRANSITION_TLCI" \
    > "$TRANSITION/old.inspect" 2>/dev/null; then
    fail "initial transition TLCI inspect failed"
fi
OLD_SOURCE_DIGEST=$(inspect_field source-set-digest "$TRANSITION/old.inspect")
OLD_CONTENT_HASH=$(inspect_field content-hash "$TRANSITION/old.inspect")
[ -n "$OLD_SOURCE_DIGEST" ] || fail "initial source-set digest is missing"
[ -n "$OLD_CONTENT_HASH" ] || fail "initial content hash is missing"
cp "$TRANSITION_TLCI" "$OLD_IMAGE"

cp "$NEW_SOURCE" "$TRANSITION_SOURCE"
TYPELISP_DEPENDENCY_TLCI_FORCE_SOURCE=1
export TYPELISP_DEPENDENCY_TLCI_FORCE_SOURCE
echo "[package-native-tlci] changed-source forced-source transition control"
if ! "$COMPILER" build \
    --manifest-path "$TRANSITION_RUNNER_MANIFEST" \
    --target "$NL_BOOTSTRAP_TARGET" \
    --backend-mode scalar \
    --opt-level 0 \
    > "$TRANSITION/source-changed.out" 2> "$TRANSITION/source-changed.err"; then
    cat "$TRANSITION/source-changed.out" >&2
    cat "$TRANSITION/source-changed.err" >&2
    fail "changed-source forced-source transition control failed"
fi
[ -s "$TRANSITION_CONSUMER_ASM" ] ||
    fail "changed-source transition consumer assembly is missing"
grep -F "dependency-tlci-verification|phase=prepared|requests=1|entries=1" \
    "$TRANSITION/source-changed.err" | \
    grep -F "|unavailable=1|metadata=0|code=0|code-bytes=0|fixup-bytes=0|entry-bytes=0|import-bytes=0" \
        >/dev/null ||
    fail "forced-source transition control retained mapped code"
assert_profile_eq dependency_tlci_native_dispatches 0 "$TRANSITION/source-changed.err"
assert_profile_eq dependency_tlci_load_failures 1 "$TRANSITION/source-changed.err"
assert_profile_eq dependency_tlci_interpreted_fallbacks 1 "$TRANSITION/source-changed.err"
cp "$TRANSITION_CONSUMER_ASM" "$SOURCE_CHANGED_CONSUMER_ASM"
unset TYPELISP_DEPENDENCY_TLCI_FORCE_SOURCE || true

case "$TRANSITION_CONSUMER/target" in
    "$ROOT"/target/package-native-tlci/*/transition/consumer/target) ;;
    *) fail "refusing unsafe transition consumer target cleanup" ;;
esac
rm -rf "$TRANSITION_CONSUMER/target"

echo "[package-native-tlci] rebuilt transition dependency build"
if ! "$COMPILER" build \
    --manifest-path "$TRANSITION_RUNNER_MANIFEST" \
    --target "$NL_BOOTSTRAP_TARGET" \
    --backend-mode scalar \
    --opt-level 0 > "$TRANSITION/new.out" 2> "$TRANSITION/new.err"; then
    cat "$TRANSITION/new.out" >&2
    cat "$TRANSITION/new.err" >&2
    fail "rebuilt transition dependency build failed"
fi
grep -F "dependency-tlci-verification|phase=prepared|requests=1|entries=1" \
    "$TRANSITION/new.err" | grep -F "|unavailable=0|metadata=0|code=1|" >/dev/null ||
    fail "rebuilt transition dependency was not admitted as code-bearing"
assert_profile_eq dependency_tlci_catalog_hits 1 "$TRANSITION/new.err"
assert_profile_eq dependency_tlci_load_failures 0 "$TRANSITION/new.err"
assert_profile_eq dependency_tlci_native_dispatches 1 "$TRANSITION/new.err"
assert_profile_eq dependency_tlci_native_expr_results 1 "$TRANSITION/new.err"
assert_profile_eq dependency_tlci_direct_expr_results 1 "$TRANSITION/new.err"
assert_profile_eq dependency_tlci_interpreted_fallbacks 0 "$TRANSITION/new.err"
grep -F "|fixture.src.lib/package-answer arity=0 calls=1" \
    "$TRANSITION/new.err" >/dev/null ||
    fail "rebuilt transition profile lacks its package-qualified macro call"
run_transition_value new 43

if ! "$COMPILER" inspect "$TRANSITION_TLCI" \
    > "$TRANSITION/new.inspect" 2>/dev/null; then
    fail "rebuilt transition TLCI inspect failed"
fi
NEW_SOURCE_DIGEST=$(inspect_field source-set-digest "$TRANSITION/new.inspect")
NEW_CONTENT_HASH=$(inspect_field content-hash "$TRANSITION/new.inspect")
[ -n "$NEW_SOURCE_DIGEST" ] || fail "rebuilt source-set digest is missing"
[ -n "$NEW_CONTENT_HASH" ] || fail "rebuilt content hash is missing"
[ "$OLD_SOURCE_DIGEST" != "$NEW_SOURCE_DIGEST" ] ||
    fail "source change did not alter the source-set digest"
[ "$OLD_CONTENT_HASH" != "$NEW_CONTENT_HASH" ] ||
    fail "source change did not alter the image content hash"
cp "$TRANSITION_TLCI" "$NEW_IMAGE"

cp "$OLD_SOURCE" "$TRANSITION_SOURCE"
cp "$OLD_IMAGE" "$TRANSITION_TLCI"
echo "[package-native-tlci] same-process transition registry lifecycle"
if ! "$COMPILER" run "$TRANSITION_HARNESS" \
    --target "$NL_BOOTSTRAP_TARGET" \
    --cfg embedded-stdlib-tlci \
    --stdlib-root stdlib \
    --stdlib-root src \
    -- "$TRANSITION_MANIFEST" "$TRANSITION_SOURCE" \
    "$OLD_SOURCE" "$NEW_SOURCE" "$TRANSITION_TLCI" \
    "$OLD_IMAGE" "$NEW_IMAGE" "fixture.src.lib/package-answer" \
    > "$TRANSITION/lifecycle.out" 2> "$TRANSITION/lifecycle.err"; then
    cat "$TRANSITION/lifecycle.out" >&2
    cat "$TRANSITION/lifecycle.err" >&2
    fail "same-process transition registry lifecycle failed"
fi
LIFECYCLE=$(grep -F \
    "package-tlci-transition|package=rebuild_fixture|classification=stale-source|stale-unavailable=1|stale-code-bytes=0|old-generation=1|stale-generation=2|rebuilt-generation=3|restored-generation=4|reused-generation=4" \
    "$TRANSITION/lifecycle.out" || true)
[ -n "$LIFECYCLE" ] || fail "same-process transition evidence is missing"

echo "[package-native-tlci] restored transition dependency build"
if ! "$COMPILER" build \
    --manifest-path "$TRANSITION_RUNNER_MANIFEST" \
    --target "$NL_BOOTSTRAP_TARGET" \
    --backend-mode scalar \
    --opt-level 0 > "$TRANSITION/restored.out" 2> "$TRANSITION/restored.err"; then
    cat "$TRANSITION/restored.out" >&2
    cat "$TRANSITION/restored.err" >&2
    fail "restored transition dependency build failed"
fi
run_transition_value restored 42
if ! "$COMPILER" inspect "$TRANSITION_TLCI" \
    > "$TRANSITION/restored.inspect" 2>/dev/null; then
    fail "restored transition TLCI inspect failed"
fi
RESTORED_SOURCE_DIGEST=$(inspect_field source-set-digest "$TRANSITION/restored.inspect")
RESTORED_CONTENT_HASH=$(inspect_field content-hash "$TRANSITION/restored.inspect")
[ "$RESTORED_SOURCE_DIGEST" = "$OLD_SOURCE_DIGEST" ] ||
    fail "restored source-set digest differs from the initial digest"
[ "$RESTORED_CONTENT_HASH" = "$OLD_CONTENT_HASH" ] ||
    fail "restored content hash differs from the initial hash"
cmp "$OLD_IMAGE" "$TRANSITION_TLCI" >/dev/null ||
    fail "restored transition image is not byte-identical to the initial image"

{
    echo "old-source-set-digest=$OLD_SOURCE_DIGEST"
    echo "new-source-set-digest=$NEW_SOURCE_DIGEST"
    echo "old-content-hash=$OLD_CONTENT_HASH"
    echo "new-content-hash=$NEW_CONTENT_HASH"
    echo "$LIFECYCLE"
} > "$TRANSITION_EVIDENCE"

echo "[package-native-tlci] Expr/Module/Decls parity and stale/rebuild lifecycle passed"

echo "[package-native-tlci] locked remote catalog and source verification"
cache_fixture="$WORKDIR/r"
cache_remote="$cache_fixture/d"
cache_app="$cache_fixture/a"
mkdir -p "$cache_remote/src" "$cache_app/src"
cp "$TRANSITION_MANIFEST" "$cache_remote/typelisp.pkg"
cp "$OLD_SOURCE" "$cache_remote/src/lib.tl"
cp "$TRANSITION_CONSUMER/src/main.tl" "$cache_app/src/main.tl"
git -C "$cache_remote" init -q
git -C "$cache_remote" add typelisp.pkg src/lib.tl
git -C "$cache_remote" -c user.name=Fixture -c user.email=fixture@example.invalid commit -q -m 'cached macro fixture'
cache_rev=$(git -C "$cache_remote" rev-parse HEAD)
# The fixture server and the compiler are native programs: give them native
# paths, as the transcript cases do.
cache_native() {
    if [ "$NL_HOST_OS" = windows ] && command -v cygpath >/dev/null 2>&1; then
        cygpath -m "$1"
    else
        printf '%s\n' "$1"
    fi
}
cache_server=$(cache_native "$cache_fixture/gh")
cache_git_server="$cache_fixture/ghs$NL_BIN_EXT"
"$COMPILER" build "$ROOT/tests/fixtures/git_http_server.tl" --opt-level 0 -o "$cache_git_server" > /dev/null
"$cache_git_server" publish "$(cache_native "$cache_remote")" "$cache_server" t/l
"$cache_git_server" serve "$(cache_native "$(command -v git)")" "$cache_server" < /dev/null > "$cache_server.log" 2>&1 &
cache_server_pid=$!
"$cache_git_server" ready "$cache_server"
cat > "$cache_app/typelisp.pkg" <<EOF_MANIFEST
(package
  (name "rebuild_consumer")
  (version "1.0.0")
  (kind "bin")
  (dependencies
    (fixture (github "t/l" (rev "$cache_rev")))))
EOF_MANIFEST

cache_build() {
    XDG_CONFIG_HOME="$cache_server/config" APPDATA="$cache_server/config" "$COMPILER" build \
        --manifest-path "$cache_app/typelisp.pkg" \
        --target "$NL_BOOTSTRAP_TARGET" --backend-mode scalar --opt-level 0 "$@"
}

cache_build > "$cache_fixture/first.out" 2> "$cache_fixture/first.err" ||
    { cat "$cache_fixture/first.err" "$cache_server/requests" "$cache_server.log" >&2 || :
      fail "remote fixture population failed"; }
cache_manifest=$(find "$cache_app/target/typelisp/cache/packages/v2/git" -name typelisp.pkg -print -quit)
[ -f "$cache_manifest" ] || fail "verified cache entry is missing"
cache_entry=$(dirname "$cache_manifest")
cache_tlci="$cache_entry/target/dev/rebuild_fixture.tlci"
[ -s "$cache_tlci" ] || fail "cached dependency image is missing"
cp "$cache_tlci" "$cache_fixture/before.tlci"
mv "$cache_remote" "$cache_fixture/offline"
rm -rf "$cache_app/target/dev"
cache_build --locked > "$cache_fixture/offline.out" 2> "$cache_fixture/offline.err" ||
    { cat "$cache_fixture/offline.err" >&2; fail "offline cache hit failed"; }
grep -F "dependency-tlci-verification|phase=prepared|requests=1|entries=1" \
    "$cache_fixture/offline.err" | grep -F "|unavailable=0|metadata=0|code=1|" >/dev/null ||
    fail "offline cache hit did not admit the code-bearing catalog"
assert_profile_eq dependency_tlci_native_dispatches 1 "$cache_fixture/offline.err"
cmp "$cache_tlci" "$cache_fixture/before.tlci" >/dev/null ||
    fail "offline hit changed the dependency image"

cp "$NEW_SOURCE" "$cache_entry/src/lib.tl"
if cache_build --locked > "$cache_fixture/changed.out" 2> "$cache_fixture/changed.err"; then
    fail "changed checkout admitted a replacement dependency image while offline"
fi
grep -F 'checkout inventory: changed file at `src/lib.tl`' "$cache_fixture/changed.err" >/dev/null ||
    { cat "$cache_fixture/changed.err" >&2; fail "changed checkout did not report its source mismatch"; }
[ ! -s "$cache_fixture/changed.out" ] || fail "changed checkout reached dependency build status"
if grep -F 'dependency-tlci-verification|phase=prepared|' "$cache_fixture/changed.err" >/dev/null; then
    fail "changed checkout reached TLCI admission"
fi
cmp "$cache_tlci" "$cache_fixture/before.tlci" >/dev/null ||
    fail "corruption changed the retained dependency image"
kill "$cache_server_pid"

# Quasiquote templates with scoped, resource, loop and SPMD forms: each case
# must dispatch natively, exit 42 on both routes, and emit the same consumer
# assembly as the forced-source route (#8547).
echo "[package-native-tlci] quasiquote template parity"
QUASIQUOTE="$WORKDIR/quasiquote"
rm -rf "$QUASIQUOTE"
mkdir -p "$QUASIQUOTE"
cp -R "$ROOT/tests/tlci/quasiquote/producer" "$QUASIQUOTE/producer"
cp -R "$ROOT/tests/tlci/quasiquote/consumer" "$QUASIQUOTE/consumer"
if ! "$COMPILER" run "$ROOT/tests/tlci/quasiquote/verify.tl" \
    --target "$NL_BOOTSTRAP_TARGET" \
    --stdlib-root stdlib \
    -- "$COMPILER" "$QUASIQUOTE" \
    > "$QUASIQUOTE/verify.out" 2> "$QUASIQUOTE/verify.err"; then
    cat "$QUASIQUOTE/verify.out" >&2
    cat "$QUASIQUOTE/verify.err" >&2
    fail "quasiquote template parity failed"
fi

# The two routes name the consumer's symbols differently (a package-qualified,
# byte-escaped mangling on the forced-source route), number lifted functions,
# function-local labels and Windows SEH unwind labels per job, spell the
# producer's abort-site path differently (absolute against package-relative;
# the line and column rows still compare), and the native route keeps an
# unreferenced consumer function the source route drops. A Windows job emits
# each distinct `.xdata` unwind record once, beside the first function with
# that frame shape, so a body skips that block; its `.pdata` row still
# compares. Compare every consumer and lifted function both routes emit,
# after normalizing exactly those names; `main` must be among them.
compare_consumer_functions() {
    awk '
        function normalize(line,    out, token) {
            gsub(/_tl___tl_package_quasiquote_5fconsumer_2fsrc_2fmain_2etl_3a_3a/, "C.", line)
            gsub(/_tl_quasiquote_consumer_src_main_/, "C.", line)
            gsub(/\.Lf[0-9]+_/, ".Lf_", line)
            gsub(/_tl_f[0-9]+/, "_tl_f", line)
            gsub(/\.L_tl_seh_end_[0-9]+/, ".L_tl_seh_end_", line)
            gsub(/\.L_tl_xdata_[0-9]+/, ".L_tl_xdata_", line)
            gsub(/\.L_tl_abort_path_[^,]*, "[^"]*"/, "PATH", line)
            out = ""
            while (match(line, /C\.[A-Za-z0-9_]+/)) {
                token = substr(line, RSTART, RLENGTH)
                gsub(/_2d|_2e|_2f|_5f/, "_", token)
                out = out substr(line, 1, RSTART - 1) token
                line = substr(line, RSTART + RLENGTH)
            }
            return out line
        }
        FNR == 1 { side = (side == "" ? "native" : "source") }
        /^[ \t]*\.pushsection[ \t]+\.xdata,/ { xdata = 1; next }
        xdata { if ($0 ~ /^[ \t]*\.popsection/) xdata = 0; next }
        /^[^ \t.][^ ]*:$/ {
            name = normalize(substr($0, 1, length($0) - 1))
            keep = (name == "main" || name == "_tl_f" || index(name, "C.") == 1)
            if (keep) seen[side, name] = 1
            next
        }
        /^[^ \t]/ && !/^\.L/ { keep = 0 }
        /^[ \t]*\.(globl|type|section)[ \t]/ { keep = 0 }
        keep { body[side, name] = body[side, name] normalize($0) "\n" }
        END {
            if (!seen["native", "main"] || !seen["source", "main"]) {
                print "main is missing"; exit 1
            }
            status = 0
            for (key in seen) {
                split(key, part, SUBSEP)
                if (part[1] == "native" && seen["source", part[2]] &&
                    body["native", part[2]] != body["source", part[2]]) {
                    print part[2]; status = 1
                }
            }
            exit status
        }' "$1" "$2"
}

for native_asm in "$QUASIQUOTE"/*.native.s; do
    case_name=$(basename "$native_asm" .native.s)
    compare_consumer_functions "$native_asm" "$QUASIQUOTE/$case_name.source.s" \
        > "$QUASIQUOTE/$case_name.diff" ||
        fail "quasiquote $case_name consumer functions differ: $(cat "$QUASIQUOTE/$case_name.diff")"
done
[ "$(ls "$QUASIQUOTE"/*.native.s | wc -l)" -eq 21 ] ||
    fail "quasiquote template parity did not save every case's assembly"
