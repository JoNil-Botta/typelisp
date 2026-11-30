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
if [ "$(wc -l < "$NORMALIZED_MANIFEST" | tr -d ' ')" -ne 84 ]; then
    echo "embedded stdlib payload must declare exactly 84 build inputs" >&2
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
LC_ALL=C comm -23 "$IMPORTED_MODULES.sorted" "$SORTED_MANIFEST" > "$MISSING_IMPORTS"
if [ -s "$MISSING_IMPORTS" ]; then
    echo "embedded stdlib payload is missing imported modules:" >&2
    sed 's/^/  stdlib\//' "$MISSING_IMPORTS" >&2
    exit 1
fi

"$COMPILER" check src/compiler_embedded_stdlib_payload.tl \
    --stdlib-root stdlib --stdlib-root src
set +e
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

# An ordinary module can share the manifest's filename. The build selection
# travels with the declaration even when the manifest is at a different path.
SELECTION_DIR="$WORKDIR/packing-selection"
mkdir -p "$SELECTION_DIR/src" "$SELECTION_DIR/offline/src"
cp stdlib/string.tl "$SELECTION_DIR/canonical-string.tl"
printf ';: Canonical prose.\n(define value : i64 42)\n' > "$SELECTION_DIR/input.tl"
cat > "$SELECTION_DIR/src/compiler_embedded_stdlib_payload.tl" <<'EOF'
(include-str-lzss witness "../input.tl")
EOF
cat > "$SELECTION_DIR/alternate_manifest.tl" <<'EOF'
(define compiler-pack-embedded-stdlib-sources : bool true)
(include-str-lzss witness "input.tl")
EOF
cat > "$SELECTION_DIR/offline/src/manifest.tl" <<'EOF'
(define compiler-pack-embedded-stdlib-sources : bool true)
(include-str-lzss witness "../stdlib/string.tl")
EOF
cat > "$SELECTION_DIR/main.tl" <<'EOF'
(import src.compiler_embedded_stdlib_payload as ordinary)
(import alternate_manifest as manifest)
(import offline.src.manifest as offline)
(import compiler_embedded_stdlib as embedded)
(import stdlib.string)

(include-str original "input.tl")
(include-str canonical-string "canonical-string.tl")

(define (restores? [frame : (& frame (__tl_dyn-array u8))] [original : (& str)]) : bool
  (match (embedded.compiler-embedded-stdlib-source-view frame true)
    [(CompilerEmbeddedStdlibSomeSource source) (string.eq source original)]
    [(CompilerEmbeddedStdlibNoSource) false]))

(define (main) : i64
  (match (embedded.compiler-embedded-stdlib-source-view (& ordinary.witness) true)
    [(CompilerEmbeddedStdlibSomeSource _) 1]
    [(CompilerEmbeddedStdlibNoSource)
      (if (and (restores? (& manifest.witness) (& original))
               (restores? (& offline.witness) (& canonical-string)))
        42
        2)]))
EOF
status=0
"$COMPILER" run "$SELECTION_DIR/main.tl" --stdlib-root stdlib --stdlib-root src || status=$?
if [ "$status" -ne 42 ]; then
    echo "embedded stdlib packing-selection verifier exited $status, expected 42" >&2
    exit 1
fi

echo "embedded stdlib build payload is complete and exact"
