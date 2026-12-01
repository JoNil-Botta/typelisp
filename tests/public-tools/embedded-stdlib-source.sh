#!/usr/bin/env sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
. "$ROOT/tests/public-tools/lib-result-checks.sh"

work=$(mktemp -d "${TMPDIR:-${TEMP:-/tmp}}/typelisp-embedded-source.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 1' HUP INT TERM
cp "$1" "$work/"
binary_name=$(basename -- "$1")
bin="./$binary_name"
cd "$work"
unset TYPELISP_STDLIB_ROOT TYPELISP_SYSROOT
host=linux
native_work=$(pwd -P)
stdlib_root="$ROOT/stdlib"
if command -v cygpath >/dev/null 2>&1; then
    host=windows
    native_work=$(cygpath -m -a -l "$work")
    stdlib_root=$(cygpath -m -a -l "$stdlib_root")
fi
uri=$(file_uri_for_path "$native_work")
fixture="$ROOT/tests/public-tools/lsp/embedded-stdlib-source"
write_json_frames "$fixture.in.json" hover.in "$native_work" "$uri"
"$bin" lsp < hover.in > embedded.out 2> embedded.err
"$bin" lsp --stdlib-root "$stdlib_root" < hover.in > explicit.out 2> explicit.err
printf '%s\t%s\t%s\t0\t%s\t%s\t%s\n' \
    "$fixture.spec.json" embedded.out embedded.err "$native_work" "$uri" embedded.errors \
    "$fixture.spec.json" explicit.out explicit.err "$native_work" "$uri" explicit.errors > checks.tsv
check_lsp_corpus_results checks.tsv "$host"
for errors in embedded.errors explicit.errors; do
    if [ -s "$errors" ]; then cat "$errors" >&2; exit 1; fi
done
cmp embedded.out explicit.out

cat > string.tl <<'TL'
;# A tiny documented string utility.
(import stdlib.string)
(define (main) : i64 0)
TL
cat > vector-core.tl <<'TL'
;# A documented generated vector.
(import stdlib.vector)
(import (vector.vector i64 core) as ints)
(define (main) : i64 0)
TL
cat > vector-full.tl <<'TL'
;# A documented generated vector.
(import stdlib.vector)
(import (vector.vector i64) as ints)
(define (main) : i64 0)
TL

# Strip the physical-path prefix from Markdown paths and their encoded ids.
# Keep declaration signatures, prose, generated identities, and anchor suffixes.
normalize_doc() {
    STDLIB_ROOT="$stdlib_root/" LC_ALL=C awk '
    function replace(line, from, to,    i, out) {
        out = ""
        while ((i = index(line, from))) {
            out = out substr(line, 1, i - 1) to
            line = substr(line, i + length(from))
        }
        return out line
    }
    BEGIN {
        prefix = ENVIRON["STDLIB_ROOT"]
        for (i = 1; i < 256; i++) code[sprintf("%c", i)] = i
        for (i = 1; i <= length(prefix); i++) {
            c = substr(prefix, i, 1)
            anchor = anchor (c ~ /[A-Za-z0-9-]/ ? c : sprintf("_%02x", code[c]))
        }
    }
    { print replace(replace($0, prefix, "stdlib/"), anchor, "stdlib_2f") }
    ' "$1"
}
for probe in string vector-core vector-full; do
    "$bin" doc "$probe.tl" -o "$probe-embedded.md"
    "$bin" doc "$probe.tl" -o "$probe-explicit.md" --stdlib-root "$stdlib_root"
    normalize_doc "$probe-explicit.md" > "$probe-control.md"
    cmp "$probe-embedded.md" "$probe-control.md"
done
grep -F 'Return a fresh active-arena String by concatenating three borrowed strings.' string-embedded.md
grep -Fx '## stdlib.vector.generated.core.i64' vector-core-embedded.md
grep -Fx '## stdlib.vector.generated.i64' vector-full-embedded.md

# A doc-only change is still authoritative when the macro catalog can use
# the equivalent compile projection. A working-directory source wins too.
mkdir override stdlib
sed 's/Return a fresh active-arena String by concatenating three borrowed strings./Changed explicit-root documentation./' \
    "$ROOT/stdlib/string.tl" > override/string.tl
"$bin" lsp --stdlib-root override < hover.in > override.out
grep -Fq 'Changed explicit-root documentation.' override.out
"$bin" doc string.tl -o override.md --stdlib-root override
grep -Fq 'Changed explicit-root documentation.' override.md
sed 's/Changed explicit-root documentation./Changed local documentation./' \
    override/string.tl > stdlib/string.tl
"$bin" lsp --stdlib-root override < hover.in > local.out
grep -Fq 'Changed local documentation.' local.out
"$bin" doc string.tl -o local.md --stdlib-root override
grep -Fq 'Changed local documentation.' local.md

printf '(import stdlib.no_such_embedded_source)\n' > unavailable.tl
if "$bin" doc unavailable.tl -o unavailable.md > unavailable.out 2> unavailable.err; then
    echo "doc unexpectedly accepted an unavailable import" >&2
    exit 1
fi
test ! -e unavailable.md
grep -F 'no_such_embedded_source' unavailable.err
