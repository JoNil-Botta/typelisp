#!/bin/sh
# Exercise the published lint command and compare both hosts with one artifact.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler
work=target/lint-baseline-cli
mkdir -p "$work"
case_dir=$(mktemp -d "$work/case.XXXXXX")
trap 'if test "$?" -ne 0 && test -f "$case_dir/log"; then tail -n 25 "$case_dir/log" >&2; fi; rm -rf "$case_dir"' EXIT
left="$case_dir/root A"
right="$case_dir/root B"
mkdir -p "$left/src" "$right/src"
base="$case_dir/debt.jsonl"
log="$case_dir/log"

lint() {
    "$COMPILER" lint "$dir/src/input.tl" --baseline-root "$dir" --baseline-package fixture --format flat "$@" >"$log" 2>&1
}
has() { grep -F "$1" "$log" >/dev/null || { cat "$log" >&2; exit 1; }; }
expect_status() {
    expected=$1
    shift
    actual=0
    lint "$@" || actual=$?
    test "$actual" -eq "$expected" || {
        echo "expected lint status $expected, got $actual for $*" >&2
        exit 1
    }
}

dir=$left
echo '(define (main [unused : i64]) : i64 0)' > "$dir/src/input.tl"
for option in --baseline --generate-baseline; do
    actual=0
    "$COMPILER" lint "$dir/src/input.tl" "$option" "" >"$log" 2>&1 || actual=$?
    test "$actual" -eq 2
    has 'baseline path must be nonempty'
done

lint --generate-baseline "$base"
cmp tests/fixtures/lint-baseline/golden.jsonl "$base"
lint --generate-baseline "$base"
cmp tests/fixtures/lint-baseline/golden.jsonl "$base"
lint --baseline "$base" --baseline-ratchet stale
has 'matched-debt=1 stale=0'
has 'unused variable: unused'

dir=$right
printf '; café\r\n\r\n(define\r\n (main [unused : i64]) : i64 0)\r\n' > "$dir/src/input.tl"
lint --baseline "$base" --baseline-ratchet stale
has 'new=0 matched-debt=1 stale=0'

echo '(define (renamed [unused : i64]) : i64 0)' > "$dir/src/input.tl"
lint --baseline "$base"
has 'new=1 matched-debt=0 stale=1'
echo '(define (main) : i64 0)' > "$dir/src/input.tl"
expect_status 1 --baseline "$base" --baseline-ratchet stale
has 'new=0 matched-debt=0 stale=1'
expect_status 2 --baseline "$case_dir/missing"

cat > "$dir/src/input.tl" <<'TL'
(defstruct Marked (:must-use) (value i64))
(defstruct Container (payload Marked))
(defmacro (identity [x : Expr]) : Expr x)
(cfg selected (define (selected [unused : i64]) : i64 0))
(define (main [box : Container]) : i64
  (identity box.payload)
  box.payload
  (Marked 1)
  (Marked 1)
  (let [x : Marked (Marked 1)]
    x
    (let [x : Marked (Marked 2)] x 0)))
TL
lint --cfg selected --generate-baseline "$base"
grep -F '"provenance":"macro-argument"' "$base" >/dev/null
grep -F '"occurrence":1' "$base" >/dev/null
test "$(grep -c '"kind":"binding-v1".*12/1:x' "$base")" -eq 2
if grep -F '"kind":"binding-v1"' "$base" | grep -q '"occurrence":1'; then exit 1; fi
grep -F 'Container' "$base" | grep -F '"kind":"binding-v1"' >/dev/null
cp "$base" "$case_dir/expected"
sed -e '1i\
(defstruct Earlier (field i64))
' -e 's/(let \[x : Marked (Marked 1)\]/(let [_earlier : i64 0] [x : Marked (Marked 1)]/' "$dir/src/input.tl" > "$dir/src/moved"
mv "$dir/src/moved" "$dir/src/input.tl"
lint --cfg selected --generate-baseline "$base"
cmp "$case_dir/expected" "$base"
lint --baseline "$base" --baseline-ratchet report
has 'stale=1 '
lint --cfg selected --generate-baseline "$base" --baseline-generated src/input.tl
grep -F '"provenance":"checked-generated"' "$base" >/dev/null

# Moving a discarded use between identical binders in opposite arms creates
# new debt. Moving the original code down the file preserves its identity.
cat > "$dir/src/input.tl" <<'TL'
(defstruct Marked (:must-use) (value i64))
(define (main [flag : bool]) : i64
  (if flag
    (let [x : Marked (Marked 1)] x x.value)
    (let [x : Marked (Marked 1)] x.value)))
TL
lint --generate-baseline "$base"
sed '1i\
;; unrelated line
' "$dir/src/input.tl" > "$dir/src/moved"
mv "$dir/src/moved" "$dir/src/input.tl"
lint --baseline "$base" --baseline-ratchet stale
has 'new=0 matched-debt=2 stale=0'
sed -e 's/] x x.value)$/] x.value)/' -e 's/] x.value)))/] x x.value)))/' "$dir/src/input.tl" > "$dir/src/moved"
mv "$dir/src/moved" "$dir/src/input.tl"
lint --baseline "$base"
has 'new=2 matched-debt=0 stale=2'

# A competing publisher owns the destination lock. A failed writer must
# preserve both its artifact and lock, and clean up its own staging directory.
cp "$base" "$case_dir/before"
mkdir "$base.lint-baseline.lock"
expect_status 2 --generate-baseline "$base"
cmp "$case_dir/before" "$base"
test -z "$(find "$case_dir" -name '.lint-baseline-*' -print)"
rmdir "$base.lint-baseline.lock"
lint --generate-baseline "$base"
test ! -e "$base.lint-baseline.lock"

# An imported member includes the module, package-relative declaration path
# and nominal owner. Both physical checkouts must encode the same bytes.
for dir in "$left" "$right"; do
    cat > "$dir/src/owner.tl" <<'TL'
(module owner)
(defstruct Marked (:must-use) (value i64))
(defstruct Container (payload Marked))
TL
    cat > "$dir/src/input.tl" <<'TL'
(import owner)
(define (read [box : owner.Container]) : i64 box.payload 0)
(define (main) : i64 0)
TL
    lint --generate-baseline "$dir/import.jsonl"
    grep -F 'src/owner.tl' "$dir/import.jsonl" | grep -F 'Container' >/dev/null
done
cmp "$left/import.jsonl" "$right/import.jsonl"
rm "$right/src/owner.tl"

# One more indistinguishable occurrence is new. Fixing both leaves two stale.
echo '(defstruct Marked (:must-use) (value i64))' > "$dir/src/input.tl"
echo '(define (main) : i64 (Marked 1) 0)' >> "$dir/src/input.tl"
lint --generate-baseline "$base"
sed 's/(Marked 1) 0/(Marked 1) (Marked 1) 0/' "$dir/src/input.tl" > "$dir/src/moved"
mv "$dir/src/moved" "$dir/src/input.tl"
lint --baseline "$base"
has 'new=1 matched-debt=1 stale=0'
lint --generate-baseline "$base"
echo '(define (main) : i64 0)' > "$dir/src/input.tl"
lint --baseline "$base"
has 'new=0 matched-debt=0 stale=2'

# A failed semantic check is tolerated as with --check, never silently: the
# syntax findings still publish and match, and the skipped file is counted.
echo '(define (main [unused : i64]) : i64 missing-binding)' > "$dir/src/input.tl"
lint --generate-baseline "$base"
has 'semantic-skipped src/input.tl'
has 'semantic-skipped=1'
grep -F '"rule":"unused-variable"' "$base" >/dev/null
lint --baseline "$base" --baseline-ratchet stale
has 'new=0 matched-debt=1 stale=0 ambiguous-or-unbaselineable=0 semantic-skipped=1'

# Bounded anchors that exceed the token limit cannot consume debt.
{
    echo '(defstruct Marked (:must-use) (value i64))'
    printf '(define (main) : i64 (Marked (begin '
    i=0
    while test "$i" -lt 260; do printf '1 '; i=$((i + 1)); done
    echo ')) 0)'
} > "$dir/src/input.tl"
lint --baseline "$base"
has 'ambiguous-or-unbaselineable '
cp "$base" "$case_dir/before"
expect_status 1 --generate-baseline "$base"
cmp "$case_dir/before" "$base"
# Equal semantic keys for different resolved binders are ambiguous. Equal
# keys for repeated uses of the same binder remain ordinary occurrences.
cat > "$dir/src/input.tl" <<'TL'
(defstruct Marked (:must-use) (value i64))
(define (main) : i64
  (let [x : Marked (Marked 1)] x 0)
  (let [x : Marked (Marked 1)] x 0))
TL
lint --baseline "$base"
has 'ambiguous-or-unbaselineable=2'
expect_status 1 --generate-baseline "$base"

sed 's/] x 0))$/] x.value))/' "$dir/src/input.tl" > "$dir/src/moved"
mv "$dir/src/moved" "$dir/src/input.tl"
lint --baseline "$base"
has 'ambiguous-or-unbaselineable=1'
expect_status 1 --generate-baseline "$base"

# An escape inside a string literal keys to the literal's token: two escapes in
# one literal are two occurrences, and moving the form keeps both rows.
cat > "$dir/src/input.tl" <<'TL'
(define (label) : String "a\0b\0")
TL
lint --generate-baseline "$base"
test "$(grep -c '"rule":"unknown-string-escape"' "$base")" -eq 2
{ echo ';; moved'; cat "$dir/src/input.tl"; } > "$dir/src/moved"
mv "$dir/src/moved" "$dir/src/input.tl"
lint --baseline "$base" --baseline-ratchet stale
has 'new=0'
has 'ambiguous-or-unbaselineable=0'

# The repository baseline unions a Linux and a Windows pass (check-tl-lint.sh).
# Each host matches its own rows and reports the other host's rows as stale,
# which the lint gates tolerate: only new or unbaselineable findings fail them.
. "$ROOT/scripts/lib-lint-baseline.sh"
linux_target="--target linux-x86_64 --cfg linux --cfg unix --cfg target-linux --cfg os-linux"
windows_target="--target windows-x86_64 --cfg windows --cfg target-windows --cfg os-windows"
cat > "$dir/src/input.tl" <<'TL'
(cfg windows (define (flag [f : i64]) : bool (not (= f 0))))
(cfg (not windows) (define (flag [f : i64]) : bool (not (= f 1))))
(define (shared [f : i64]) : bool (not (= f 2)))
TL
# shellcheck disable=SC2086 # the target options are deliberately split
lint $linux_target --generate-baseline "$case_dir/linux.jsonl"
# shellcheck disable=SC2086
lint $windows_target --generate-baseline "$case_dir/windows.jsonl"
test "$(grep -c '"occurrence"' "$case_dir/linux.jsonl")" -eq 2
test "$(grep -c '"occurrence"' "$case_dir/windows.jsonl")" -eq 2
lint_baseline_union "$base" "$case_dir/windows.jsonl" "$case_dir/linux.jsonl"
test "$(grep -c '"occurrence"' "$base")" -eq 3
lint_baseline_union "$case_dir/reunion.jsonl" "$base" "$case_dir/linux.jsonl"
cmp "$base" "$case_dir/reunion.jsonl"
for target in "$linux_target" "$windows_target" ""; do
    # shellcheck disable=SC2086
    expect_status 0 $target --baseline "$base"
    has 'new=0 matched-debt=2 stale=1'
    lint_baseline_clean "$log"
    # shellcheck disable=SC2086
    expect_status 1 $target --baseline "$base" --baseline-ratchet stale
done

# The repository baseline is sharded per source (lib-lint-baseline.sh): a new
# finding in one source rewrites only that source's shard, a source whose debt
# is gone loses its shard, and selection reassembles the canonical artifact.
shards="$case_dir/shards"
row() {
    printf '{"path":"%s","owner":"decl-v1/6:define1:%s","rule":"dead-code","kind":"tokens-v1","anchor":"a","provenance":"editable-source","occurrence":0}\n' "$1" "$2"
}
artifact() {
    printf '%s\n' "$LINT_BASELINE_HEADER"
    for spec in "$@"; do row "${spec%:*}" "${spec#*:}"; done
}
shard_list() { (cd "$shards" && find . -type f | LC_ALL=C sort); }
artifact src/a.tl:f src/b.tl:f tests/c.tl:f > "$case_dir/sharded.jsonl"
lint_baseline_write "$case_dir/sharded.jsonl" "$shards"
cp -R "$shards" "$case_dir/shards.before"
artifact src/a.tl:f src/b.tl:f src/b.tl:g tests/c.tl:f > "$case_dir/sharded.jsonl"
lint_baseline_write "$case_dir/sharded.jsonl" "$shards"
cmp "$shards/src/a.tl.jsonl" "$case_dir/shards.before/src/a.tl.jsonl"
cmp "$shards/tests/c.tl.jsonl" "$case_dir/shards.before/tests/c.tl.jsonl"
! cmp -s "$shards/src/b.tl.jsonl" "$case_dir/shards.before/src/b.tl.jsonl" || exit 1
test "$(shard_list)" = "$(printf './src/a.tl.jsonl\n./src/b.tl.jsonl\n./tests/c.tl.jsonl')"
printf 'tests/c.tl\nsrc/unlisted.tl\nsrc/b.tl\nsrc/a.tl\n' > "$case_dir/selected"
(LINT_BASELINE=$shards && lint_baseline_select "$case_dir/selected" "$case_dir/reassembled.jsonl")
cmp "$case_dir/sharded.jsonl" "$case_dir/reassembled.jsonl"
printf 'src/unlisted.tl\n' > "$case_dir/selected"
! (LINT_BASELINE=$shards && lint_baseline_select "$case_dir/selected" "$case_dir/none.jsonl") || exit 1
test ! -e "$case_dir/none.jsonl"
artifact src/b.tl:f src/b.tl:g tests/c.tl:f > "$case_dir/sharded.jsonl"
lint_baseline_write "$case_dir/sharded.jsonl" "$shards"
test "$(shard_list)" = "$(printf './src/b.tl.jsonl\n./tests/c.tl.jsonl')"
artifact src/b.tl:f tests/c.tl:f src/b.tl:g > "$case_dir/sharded.jsonl"
! lint_baseline_write "$case_dir/sharded.jsonl" "$shards" 2> "$log" || exit 1
has 'not contiguous'
test "$(shard_list)" = "$(printf './src/b.tl.jsonl\n./tests/c.tl.jsonl')"
test ! -e "$shards.tmp"

echo '(package (name "fixture") (version "0.1.0") (kind "bin"))' > "$dir/typelisp.pkg"
echo '(define (main) : i64 0)' > "$dir/src/input.tl"
mv "$dir/src/input.tl" "$dir/src/main.tl"
"$COMPILER" lint --manifest-path "$dir/typelisp.pkg" --generate-baseline "$case_dir/package.jsonl" > "$log"
"$COMPILER" lint --manifest-path "$dir/typelisp.pkg" --baseline "$case_dir/package.jsonl" --baseline-ratchet stale > "$log"
has 'new=0 matched-debt=0 stale=0'
cat >> "$dir/src/main.tl" <<'TL'
(define (orphan) : i64 1)
;; lint-allow: dead-code
(define (suppressed) : i64 2)
TL
actual=0
"$COMPILER" lint --manifest-path "$dir/typelisp.pkg" --format flat --check > "$case_dir/plain" || actual=$?
test "$actual" -eq 1
"$COMPILER" lint --manifest-path "$dir/typelisp.pkg" --format flat --generate-baseline "$case_dir/package.jsonl" > "$log"
sed '/^lint baseline:/,$d' "$log" > "$case_dir/generated-diagnostics"
cmp "$case_dir/plain" "$case_dir/generated-diagnostics"
has 'lint: 1 finding(s)'
test "$(grep -c '"rule":"dead-code"' "$case_dir/package.jsonl")" -eq 1
"$COMPILER" lint --manifest-path "$dir/typelisp.pkg" --baseline "$case_dir/package.jsonl" --baseline-ratchet stale > "$log"
has 'new=0 matched-debt=1 stale=0'
echo 'Lint baseline public CLI passed.'
