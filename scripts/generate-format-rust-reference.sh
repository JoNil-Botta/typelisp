#!/usr/bin/env sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
export LC_ALL=C

fail() { printf 'format-rust-reference: %s\n' "$*" >&2; exit 1; }

mode=verify
case "$#:$*" in
    0:) ;;
    1:--emit) mode=emit ;;
    *) fail "usage: scripts/generate-format-rust-reference.sh [--emit]" ;;
esac

rustc_bin=${RUSTC:-rustc}
version=$("$rustc_bin" --version) || fail "could not run $rustc_bin --version"
pinned='rustc 1.98.0 (88d9e12ae 2026-08-18)'
[ "$version" = "$pinned" ] || fail "requires $pinned; got $version"

reference=tests/fixtures/format-rust-reference
manifest=tests/format_conformance/manifest.tsv
runtime=tests/format_conformance/runtime
work_root=$ROOT/target/exp/format-rust-reference
mkdir -p "$work_root"
work=$(mktemp -d "$work_root/replay.XXXXXX")
printf 'format-rust-reference: generated files under %s\n' "$work"
mkdir "$work/parity" "$work/differences"
bin=$work/reference
case "$(uname -s)" in
    MINGW* | MSYS* | CYGWIN*) bin=$bin.exe ;;
esac

{
    printf '%s\n' "$version"
    sha256sum scripts/generate-format-rust-reference.sh "$reference/reference.rs" "$reference/compile-probes.tsv"
} > "$work/provenance.txt"
"$rustc_bin" --edition=2021 -D warnings "$reference/reference.rs" -o "$bin"
"$bin" runtime "$work/parity"
"$bin" approved-differences "$work/differences"

# Validate the IDs and expected paths before using them as filenames. The
# offline verifier owns the full matrix and manifest schema.
awk -F '\t' -v runtime="$runtime/" 'NR > 2 {
    if ($2 !~ /^[a-z0-9][a-z0-9-]+$/ || seen[$2]++ ||
        ($11 != "green" && $11 != "approved-difference")) exit 1
    if ($3 == "property") next
    if (($3 != "compile-fail" && $3 != "runtime-success") ||
        ($3 == "runtime-success" && $6 != runtime $2 ".expected")) exit 1
    print $2 "\t" $3 "\t" $7 "\t" $11
}' "$manifest" > "$work/inventory" || fail "invalid reference inventory"

tab=$(printf '\t')
while IFS="$tab" read -r id kind destination status; do
    [ "$kind" = runtime-success ] || continue
    case "$status" in
        green) group=parity ;;
        approved-difference) group=differences ;;
    esac
    case "$destination" in
        stdout | stderr)
            [ ! -e "$work/$group/$id" ] || fail "duplicate generator output for $id"
            "$bin" "$id" > "$work/stdout" 2> "$work/stderr" || {
                cat "$work/stderr" >&2
                fail "could not run $id"
            }
            case "$destination" in
                stdout) stream=stdout unused=stderr ;;
                stderr) stream=stderr unused=stdout ;;
            esac
            [ ! -s "$work/$unused" ] || fail "$id wrote unexpected $unused"
            mv "$work/$stream" "$work/$group/$id"
            ;;
    esac
done < "$work/inventory"

for pair in 'parity green' 'differences approved-difference'; do
    set -- $pair
    awk -F '\t' -v status="$2" '$2 == "runtime-success" && $4 == status { print $1 }' \
        "$work/inventory" | sort > "$work/declared"
    ls -1 "$work/$1" | sort > "$work/generated"
    diff -u "$work/declared" "$work/generated" || fail "$1 runtime coverage drift"
done

awk -F '\t' '$2 == "compile-fail" { print $1 }' "$work/inventory" | sort > "$work/declared"
awk -F '\t' 'NR > 1 { print $1 }' "$reference/compile-probes.tsv" | sort > "$work/generated"
diff -u "$work/declared" "$work/generated" || fail "compile-probe coverage drift"
tail -n +2 "$reference/compile-probes.tsv" > "$work/probes"
while IFS="$tab" read -r id verdict diagnostic statements; do
    printf 'fn main() { %s }\n' "$statements" > "$work/$id.rs"
    rc=0
    "$rustc_bin" --edition=2021 --crate-name=compile_probe --emit=metadata --color=never \
        "$work/$id.rs" -o "$work/compile-probe.rmeta" > "$work/$id.log" 2>&1 || rc=$?
    case "$verdict:$rc" in
        accept:0) [ "$diagnostic" = - ] && continue ;;
        reject:1)
            sed -n 's/^error\(\[[^]]*\]\)\{0,1\}: //p' "$work/$id.log" > "$work/errors"
            grep -Fxq -- "$diagnostic" "$work/errors" && continue ;;
    esac
    cat "$work/$id.log" >&2
    fail "$id did not reproduce Rust compile verdict ($verdict)"
done < "$work/probes"

# These adaptations keep the rendered bytes for the selected inputs. Keep the
# TypeLisp goldens outside --emit so changes to the adaptation get reviewed.
for generated in "$work/differences/"*; do
    id=$(basename "$generated")
    case "$id" in
        precision-bytes)
            dd if="$generated" of="$work/leading-byte" bs=1 count=1 2>/dev/null
            cmp -s "$runtime/$id.expected" "$work/leading-byte" ||
                fail "$id must contain exactly the leading byte of the Rust output"
            if cmp -s "$runtime/$id.expected" "$generated"; then
                fail "$id lost the checked byte-versus-scalar difference"
            fi
            ;;
        precision-named | replay-nested | rust-doc-format | selector-pointer | width-named)
            cmp -s "$runtime/$id.expected" "$generated" ||
                fail "$id bytes drifted across the approved adaptation"
            ;;
        *) fail "missing reproduction policy for approved difference $id" ;;
    esac
done

drift=0
compare_or_emit() {
    if [ "$mode" = emit ]; then
        cp "$1" "$2"
    elif ! cmp -s "$2" "$1"; then
        printf 'format-rust-reference: byte drift in %s\n' "$2" >&2
        diff -u "$2" "$1" >&2 || :
        drift=1
    fi
}

for generated in "$work/parity/"*; do
    compare_or_emit "$generated" "$runtime/$(basename "$generated").expected"
done
compare_or_emit "$work/differences/precision-bytes" "$reference/precision-bytes.expected"
compare_or_emit "$work/provenance.txt" "$reference/provenance.txt"
[ "$drift" -eq 0 ] || fail "reference drift detected"
printf 'format-rust-reference: %s passed (%s runtime outputs, %s compile probes)\n' \
    "$mode" "$(awk -F '\t' '$2 == "runtime-success" { count++ } END { print count }' "$work/inventory")" \
    "$(awk 'END { print NR }' "$work/probes")"
