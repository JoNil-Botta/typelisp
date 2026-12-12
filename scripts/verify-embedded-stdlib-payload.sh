#!/usr/bin/env sh
set -eu

# Validate the explicit build inputs and prove every payload decodes exactly to
# its source with the top-level inline tests blanked (#8713) and prose comments
# cut to their first `;` (#8659).
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

if [ "$#" -ne 0 ]; then
    echo "usage: scripts/verify-embedded-stdlib-payload.sh" >&2
    exit 2
fi

. "$ROOT/scripts/lib-gate.sh"
gate_compiler

WORKDIR=target/embedded-stdlib-payload-verify
NORMALIZED_MANIFEST="$WORKDIR/modules.txt"
mkdir -p "$WORKDIR"
awk '
function emit_input() {
    path = declaration
    sub(/^[^"]*"\.\.\/stdlib\//, "", path)
    sub(/".*$/, "", path)
    print path
    declaration = ""
    collecting = 0
}
/^\(include-str-lzss([ \t]|$)/ {
    declaration = $0
    collecting = 1
    if ($0 ~ /\)[ \t]*$/) {
        emit_input()
    }
    next
}
collecting {
    declaration = declaration " " $0
    if ($0 ~ /\)[ \t]*$/) {
        emit_input()
    }
}
' src/compiler_embedded_stdlib_payload.tl > "$NORMALIZED_MANIFEST"

if [ ! -s "$NORMALIZED_MANIFEST" ]; then
    echo "embedded stdlib payload has no build inputs" >&2
    exit 1
fi
if [ "$(wc -l < "$NORMALIZED_MANIFEST" | tr -d ' ')" -ne 162 ]; then
    echo "embedded stdlib payload must declare exactly 162 build inputs" >&2
    exit 1
fi
if grep -n -v '^[A-Za-z0-9_][A-Za-z0-9_/]*\.tl$' "$NORMALIZED_MANIFEST" \
    > "$WORKDIR/invalid-manifest-lines.txt"; then
    echo "embedded stdlib payload manifest has invalid module suffixes" >&2
    sed 's/^/  /' "$WORKDIR/invalid-manifest-lines.txt" >&2
    exit 1
fi
LC_ALL=C sort "$NORMALIZED_MANIFEST" | uniq -d > "$WORKDIR/duplicate-manifest-lines.txt"
if [ -s "$WORKDIR/duplicate-manifest-lines.txt" ]; then
    echo "embedded stdlib payload manifest has duplicate modules" >&2
    sed 's/^/  /' "$WORKDIR/duplicate-manifest-lines.txt" >&2
    exit 1
fi
while IFS= read -r suffix; do
    if [ ! -f "stdlib/$suffix" ]; then
        echo "embedded stdlib payload source is missing: stdlib/$suffix" >&2
        exit 1
    fi
done < "$NORMALIZED_MANIFEST"

# Each query group of compiler-embedded-stdlib-payload-define-query is one
# function body; more than 16 arms in one body exceeds the ownership graph's
# limits and stage0's memory. Count the string arms of every `(match suffix`.
if ! awk '
/^      \(match suffix$/ { group++; arms = 0; inside = 1; next }
inside && /^        \["/ { arms++ }
inside && /^        \[_ / {
    if (arms > 16) {
        printf "embedded stdlib payload query group %d has %d arms (max 16)\n", group, arms
        bad = 1
    }
    if (arms == 0) {
        printf "embedded stdlib payload query group %d has no arms\n", group
        bad = 1
    }
    inside = 0
}
END { if (group == 0) { print "embedded stdlib payload defines no query groups"; bad = 1 }; exit bad }
' src/compiler_embedded_stdlib_payload.tl > "$WORKDIR/query-groups.txt"; then
    sed 's/^/  /' "$WORKDIR/query-groups.txt" >&2
    exit 1
fi

SORTED_MANIFEST="$WORKDIR/modules-sorted.txt"
IMPORTED_MODULES="$WORKDIR/imported-modules.txt"
MISSING_IMPORTS="$WORKDIR/missing-imports.txt"
LC_ALL=C sort -u "$NORMALIZED_MANIFEST" > "$SORTED_MANIFEST"
: > "$IMPORTED_MODULES"
while IFS= read -r suffix; do
    sed '/^[[:space:]]*;/d' "stdlib/$suffix" |
        grep -oE '\(import[[:space:]]+stdlib(\.[A-Za-z0-9_]+)+' \
        >> "$IMPORTED_MODULES" || true
done < "$NORMALIZED_MANIFEST"
sed 's/.*stdlib\.//' "$IMPORTED_MODULES" |
    tr '.' '/' |
    sed 's/$/.tl/' |
    LC_ALL=C sort -u > "$IMPORTED_MODULES.sorted"
LC_ALL=C comm -23 "$IMPORTED_MODULES.sorted" "$SORTED_MANIFEST" \
    > "$MISSING_IMPORTS.candidates"
# `(import stdlib.mod.Item)` selects an item of stdlib/mod.tl when no module
# file stdlib/mod/Item.tl exists, so it needs the parent module embedded.
: > "$MISSING_IMPORTS"
while IFS= read -r module; do
    if [ -f "stdlib/$module" ] ||
        ! grep -qxF "${module%/*}.tl" "$SORTED_MANIFEST"; then
        printf '%s\n' "$module" >> "$MISSING_IMPORTS"
    fi
done < "$MISSING_IMPORTS.candidates"
if [ -s "$MISSING_IMPORTS" ]; then
    echo "embedded stdlib payload is missing imported modules:" >&2
    sed 's/^/  stdlib\//' "$MISSING_IMPORTS" >&2
    exit 1
fi

"$COMPILER" check src/compiler_embedded_stdlib_payload.tl \
    --stdlib-root stdlib --stdlib-root src
set +e
TYPELISP_EMBEDDED_STDLIB_SOURCE_MANIFEST=src/compiler_embedded_stdlib_payload.tl \
    "$COMPILER" run tools/embedded-stdlib-payload/verify.tl \
    --stdlib-root stdlib --stdlib-root src -- "$NORMALIZED_MANIFEST"
status=$?
set -e
if [ "$status" -ne 42 ]; then
    echo "embedded stdlib exact-source verifier exited $status, expected 42" >&2
    exit 1
fi

# Compile the same explicit build input twice, then change one source byte and
# require the emitted assembly to change without touching any checked-in file.
MUTATION_DIR="$WORKDIR/source-mutation"
mkdir -p "$MUTATION_DIR"
cat > "$MUTATION_DIR/main.tl" <<'EOF'
(include-str-lzss payload "payload.txt")
(define (main) : i64 (array-length payload))
EOF
printf 'payload-A\n' > "$MUTATION_DIR/payload.txt"
"$COMPILER" compile "$MUTATION_DIR/main.tl" -o "$MUTATION_DIR/a.s" \
    --stdlib-root stdlib --opt-level 0
"$COMPILER" compile "$MUTATION_DIR/main.tl" -o "$MUTATION_DIR/a-repeat.s" \
    --stdlib-root stdlib --opt-level 0
if ! cmp -s "$MUTATION_DIR/a.s" "$MUTATION_DIR/a-repeat.s"; then
    echo "embedded stdlib build payload is not deterministic" >&2
    exit 1
fi
printf 'payload-B\n' > "$MUTATION_DIR/payload.txt"
"$COMPILER" compile "$MUTATION_DIR/main.tl" -o "$MUTATION_DIR/b.s" \
    --stdlib-root stdlib --opt-level 0
if cmp -s "$MUTATION_DIR/a.s" "$MUTATION_DIR/b.s"; then
    echo "embedded stdlib build input mutation did not change compiler output" >&2
    exit 1
fi

# The producer selects a resolved path. The default filename and two
# ordinary bindings with the old spelling must have no effect.
SELECTION_DIR="$WORKDIR/packing-selection"
mkdir -p "$SELECTION_DIR/src" "$SELECTION_DIR/ordinary" "$SELECTION_DIR/offline/src"
cp stdlib/string.tl "$SELECTION_DIR/canonical-string.tl"
printf ';: Canonical prose.\n(define value : i64 42)\n' > "$SELECTION_DIR/input.tl"
cat > "$SELECTION_DIR/src/compiler_embedded_stdlib_payload.tl" <<'EOF'
(include-str-lzss witness "../input.tl")
EOF
cat > "$SELECTION_DIR/alternate_manifest.tl" <<'EOF'
(include-str-lzss witness "input.tl")
EOF
cat > "$SELECTION_DIR/offline/src/manifest.tl" <<'EOF'
(include-str-lzss witness "../stdlib/string.tl")
EOF
for boolean in false true; do
    cat > "$SELECTION_DIR/ordinary/marker_$boolean.tl" <<EOF
(define compiler-pack-embedded-stdlib-sources : bool $boolean)
(include-str-lzss witness "../input.tl")
EOF
done
cat > "$SELECTION_DIR/main.tl" <<'EOF'
(import src.compiler_embedded_stdlib_payload as ordinary)
(import ordinary.marker_false as marker_false)
(import ordinary.marker_true as marker_true)
(import alternate_manifest as manifest)
(cfg offline (import offline.src.manifest as offline))
(import compiler_embedded_stdlib as embedded)
(import stdlib.string)

(include-str original "input.tl")
(include-str canonical-string "canonical-string.tl")

(define (restores? [frame : (& frame (__tl_dyn-array u8))] [original : (& str)]) : bool
  (match (embedded.compiler-embedded-stdlib-source-view frame true)
    [(CompilerEmbeddedStdlibSomeSource source) (string.eq source original)]
    [(CompilerEmbeddedStdlibNoSource) false]))

(define (projects? [frame : (& frame (__tl_dyn-array u8))]) : bool
  (and
    (match (embedded.compiler-embedded-stdlib-source-view frame true)
      [(CompilerEmbeddedStdlibSomeSource _) false]
      [(CompilerEmbeddedStdlibNoSource) true])
    (match (embedded.compiler-embedded-stdlib-source-view frame false)
      [(CompilerEmbeddedStdlibSomeSource source)
        (string.eq source "\n(define value : i64 42)\n")]
      [(CompilerEmbeddedStdlibNoSource) false])))

(define (main) : i64
  (if (and (projects? (& ordinary.witness))
           (projects? (& marker_false.witness))
           (projects? (& marker_true.witness))
           (cfg offline
             (and (projects? (& manifest.witness))
                  (restores? (& offline.witness) (& canonical-string)))
             (restores? (& manifest.witness) (& original))))
    42
    1))
EOF
for route in disk embedded; do
    manifest="$SELECTION_DIR/./alternate_manifest.tl"
    set --
    if [ "$route" = embedded ]; then
        manifest="$SELECTION_DIR/offline/src/manifest.tl"
        set -- --cfg offline
    fi
    status=0
    TYPELISP_EMBEDDED_STDLIB_SOURCE_MANIFEST="$manifest" \
        "$COMPILER" run "$SELECTION_DIR/main.tl" --stdlib-root stdlib --stdlib-root src "$@" || status=$?
    if [ "$status" -ne 42 ]; then
        fail "embedded stdlib $route packing-selection verifier exited $status, expected 42"
    fi
done

gate_compiler_absolute
ORIGIN_DIR="$WORKDIR/source-origin"
mkdir -p "$ORIGIN_DIR/stdlib"
rm -f "$ORIGIN_DIR/stdlib/string.tl"
status=0
(
    cd "$ORIGIN_DIR"
    unset TYPELISP_STDLIB_ROOT
    TYPELISP_SYSROOT=none \
    TYPELISP_EMBEDDED_STDLIB_SOURCE_MANIFEST=../../../src/compiler_embedded_stdlib_payload.tl \
        "$COMPILER" run "$ROOT/tools/embedded-stdlib-payload/source-origin.tl" --stdlib-root "$ROOT/src"
) || status=$?
if [ "$status" -ne 42 ]; then
    fail "embedded stdlib source-origin verifier exited $status, expected 42"
fi

echo "embedded stdlib build payload is complete and exact"
