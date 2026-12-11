#!/usr/bin/env bash
# Compare the `check` diagnostics two compilers report on every tests/**/*.tl.
#
# usage: scripts/compare-check-diagnostics.sh <base-typelisp> <head-typelisp> <out-dir> [jobs]
#
# Each compiler checks every test file from the repository root (so reported
# paths match); outputs land in <out-dir>/base and <out-dir>/head, and the
# script prints `diff -r` of the two trees. Exit status 0 means every file
# reported byte-identical diagnostics (same messages at the same spans).
set -u
if [ $# -lt 3 ]; then
    echo "usage: $0 <base-typelisp> <head-typelisp> <out-dir> [jobs]" >&2
    exit 2
fi
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BASE=$(realpath "$1")
HEAD=$(realpath "$2")
OUT=$3
JOBS=${4:-$(nproc)}
mkdir -p "$OUT/base" "$OUT/head"
OUT=$(realpath "$OUT")
cd "$ROOT" || exit 2
export OUT
check_one() {
    compiler=$1 side=$2 file=$3
    name=$(printf '%s' "$file" | tr '/' '_')
    timeout 300 "$compiler" check "$file" >"$OUT/$side/$name.out" 2>&1
    echo "exit=$?" >>"$OUT/$side/$name.out"
}
export -f check_one
find tests -name '*.tl' | sort >"$OUT/files.txt"
for side in base head; do
    compiler=$BASE
    [ "$side" = head ] && compiler=$HEAD
    xargs -P "$JOBS" -I{} bash -c 'check_one "$0" "$1" "$2"' "$compiler" "$side" {} <"$OUT/files.txt"
done
diff -r "$OUT/base" "$OUT/head" >"$OUT/diff.txt"
status=$?
echo "files: $(wc -l <"$OUT/files.txt")  differing: $(grep -c '^diff -r' "$OUT/diff.txt")"
exit "$status"
