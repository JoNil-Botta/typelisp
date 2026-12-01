#!/usr/bin/env sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler

work="$ROOT/target/exp/verify-idna"
mkdir -p "$work"
ext=
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) ext=.exe ;; esac

for opt in 0 2; do
    for fixture in tests/inline/idna/net_idna_api.tl tests/inline/idna/net_idna_punycode.tl \
        tests/inline/idna/net_idna_x509.tl examples/idna/lookup.tl; do
        name=$(basename "$fixture" .tl)
        exe="$work/$name-O$opt$ext"
        "$COMPILER" build "$fixture" --stdlib-root "$ROOT/stdlib" --opt-level "$opt" -o "$exe"
        "$exe"
    done
done

if "$COMPILER" check tests/inline/idna/net_idna_forge_reject.tl --stdlib-root "$ROOT/stdlib" > "$work/forge.log" 2>&1; then
    fail 'IDNA canonical domain constructor unexpectedly accessible'
fi
grep -F 'opaque field' "$work/forge.log" > /dev/null || { cat "$work/forge.log" >&2; exit 1; }

# Test the runtime profile guard and closed rule dispatch against isolated
# replacements. The offline Unicode data gate audits the full table bytes.
alt="$work/alternate"
mkdir -p "$alt/generated" "$alt/net"
cp stdlib/net_idna.tl stdlib/idna_unicode12.tl "$alt/"
cp stdlib/net/idna_*.tl "$alt/net/"
cp tests/inline/idna/net_idna_api.tl "$work/profile-test.tl"
for mutation in schema version context; do
    mode=profile
    case "$mutation" in
        schema) replacement='s/"typelisp-idna-unicode12-v1"/"typelisp-idna-unicode12-v2"/' ;;
        version) replacement='s/^  "12\.0\.0")/  "17.0.0")/' ;;
        context) replacement='s/0000B70000B70301/0000B70000B70A01/'; mode=context ;;
    esac
    sed "$replacement" stdlib/generated/idna_unicode12_data.tl > "$alt/generated/idna_unicode12_data.tl"
    (
        cd "$work"
        "$COMPILER" build profile-test.tl --stdlib-root "$alt" --stdlib-root "$ROOT/stdlib" \
            --opt-level 0 -o "$work/$mutation$ext"
        "$work/$mutation$ext" "$mode"
    )
done

echo 'IDNA: RFC 3492 vectors, strict lookup, DNS/X.509 handoffs and bounds passed at O0/O2'
