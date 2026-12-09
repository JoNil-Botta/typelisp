#!/usr/bin/env sh
# verify-ffi-header-c.sh - the committed C header goldens are exactly what
# `typelisp header` renders, and they compile as strict C11 and C++11.
#
# For each tests/integration/ffi_header_<case>.tl fixture, whose golden header
# and C driver live in benchmarks/ffi_header_<case>/ (C sources are only
# allowed there):
#   1. regenerate the header and the canonical ABI table for linux-x86_64 and
#      windows-x86_64 and diff them with the committed goldens. The Windows
#      header must equal the Linux golden except for its target ABI line;
#   2. compile the golden header and the fixture's C driver with -std=c11
#      -Wall -Wextra -Werror -pedantic (the header carries a static assertion
#      per struct size, alignment and field offset in both dialects); when
#      `c++` exists, include the header from a C++11 translation unit too.
# Step 1 never depends on a C compiler. A missing `cc` fails the gate; a
# missing `c++` is reported as such, never as a pass of that step.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
COMPILER=${TYPELISP_BIN:-${1:-}}
[ -n "$COMPILER" ] || {
    echo "verify-ffi-header-c: set TYPELISP_BIN or pass the compiler path" >&2
    exit 2
}
WORK="$ROOT/target/verify-ffi-header-c"
rm -rf "$WORK"
mkdir -p "$WORK"
FIXTURES=tests/integration/ffi_header_
LINUX_LINE='linux-x86_64 (System V AMD64 psABI, LP64)'
WINDOWS_LINE='windows-x86_64 (Microsoft x64, LLP64)'
failures=0

fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

# case|exports
CASES='basic|fh_add fh_widen fh_mix fh_vec_dot fh_rec_fill fh_is_positive fh_counter_bump fh_answer fh_spill
opaque|fo_session_init fo_session_hit fo_session_id
byvalue|fb_bool_xor fb_bool_count fb_vec3_scale fb_int_float_step fb_rgb_invert fb_rgb_bright fb_big_shift fb_big_sum fb_mixed_swap fb_segment_flip fb_tagged_bump fb_spill'

while IFS='|' read -r case exports; do
    [ -n "$case" ] || continue
    golden="benchmarks/ffi_header_$case/ffi_header_$case.h"
    for target in linux-x86_64 windows-x86_64; do
        flags=
        for name in $exports; do
            flags="$flags --export $name"
        done
        out="$WORK/$case.$target.h"
        abi="$WORK/$case.$target.abi"
        # shellcheck disable=SC2086
        if ! "$COMPILER" header "${FIXTURES}$case.tl" $flags \
            --target "$target" --out "$out" > "$WORK/$case.$target.log" 2>&1; then
            fail "$case/$target: typelisp header failed"
            cat "$WORK/$case.$target.log" >&2
            continue
        fi
        # shellcheck disable=SC2086
        if ! "$COMPILER" header "${FIXTURES}$case.tl" $flags \
            --target "$target" --emit-abi --out "$abi" >> "$WORK/$case.$target.log" 2>&1; then
            fail "$case/$target: typelisp header --emit-abi failed"
            cat "$WORK/$case.$target.log" >&2
            continue
        fi
        if [ "$target" = windows-x86_64 ]; then
            grep -qxF " * Target ABI: $WINDOWS_LINE" "$out" ||
                fail "$case/$target: missing the Windows target ABI line"
            sed "s| \\* Target ABI: $WINDOWS_LINE| * Target ABI: $LINUX_LINE|" "$out" > "$out.normalized"
            out="$out.normalized"
        fi
        if ! cmp -s "$golden" "$out"; then
            fail "$case/$target: rendered header differs from $golden"
            diff -u "$golden" "$out" >&2 || true
        fi
        if ! cmp -s "${FIXTURES}$case.$target.abi" "$abi"; then
            fail "$case/$target: ABI table differs from ${FIXTURES}$case.$target.abi"
            diff -u "${FIXTURES}$case.$target.abi" "$abi" >&2 || true
        fi
    done
done <<CASES_EOF
$CASES
CASES_EOF

# #8737: an (:opaque) aggregate is only ever forward-declared.
grep -qxF 'typedef struct Session Session;' "benchmarks/ffi_header_opaque/ffi_header_opaque.h" ||
    fail "opaque: missing the Session forward declaration"
if grep -q 'struct Session {' "benchmarks/ffi_header_opaque/ffi_header_opaque.h"; then
    fail "opaque: the header defines the opaque Session"
fi

if command -v cc > /dev/null 2>&1; then
    for case in basic opaque byvalue; do
        if ! cc -std=c11 -Wall -Wextra -Werror -pedantic \
            -c "benchmarks/ffi_header_$case/baseline.c" -o "$WORK/$case.driver.o" \
            > "$WORK/$case.cc.log" 2>&1; then
            fail "$case: the C11 driver does not compile against the golden header"
            cat "$WORK/$case.cc.log" >&2
        fi
    done
    echo "cc: strict C11 consumers compiled"
else
    fail "cc unavailable: the strict C11 consumer compile cannot run"
fi

if command -v c++ > /dev/null 2>&1; then
    for case in basic opaque byvalue; do
        printf '#include "ffi_header_%s.h"\nint main() { return 0; }\n' "$case" > "$WORK/$case.cpp"
        if ! c++ -std=c++11 -Wall -Wextra -Werror -pedantic -I "benchmarks/ffi_header_$case" \
            -fsyntax-only "$WORK/$case.cpp" > "$WORK/$case.cxx.log" 2>&1; then
            fail "$case: the golden header does not compile as C++11"
            cat "$WORK/$case.cxx.log" >&2
        fi
    done
    echo "c++: C++11 consumers compiled"
else
    echo "c++ unavailable: C++11 consumer compile not run"
fi

if [ "$failures" -ne 0 ]; then
    echo "verify-ffi-header-c: $failures failure(s)" >&2
    exit 1
fi
echo "verify-ffi-header-c: header goldens match and compile"
