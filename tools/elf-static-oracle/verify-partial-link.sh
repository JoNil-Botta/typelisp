#!/bin/sh
# Two-stage oracle for the ET_REL partial link (#8248). Objects go through
# our `--relocatable` and are then final-linked by the internal static linker
# and by GNU ld. Each program must behave exactly like the originals linked
# directly: mixed TypeLisp + GCC/Clang objects, constructor-array priorities,
# and COMDAT groups that survive a second partial link with one winner.
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"
TL=${TYPELISP_BIN:?compiler required}
case "$TL" in */*) ;; *) TL=$(command -v "$TL");; esac
case "$TL" in /*) ;; *) TL="$ROOT/$TL";; esac
WORK="$ROOT/target/exp/elf-partial-link"
mkdir -p "$WORK"
RUN=$(mktemp -d "$WORK/run.XXXXXXXX")
trap 'rm -rf "$RUN"' EXIT
for tool in ld as ar readelf cmp; do command -v "$tool" >/dev/null; done
"$TL" build tools/elf-static-oracle/main.tl --stdlib-root tools/linker-bench \
    --stdlib-root src --stdlib-root stdlib -o "$RUN/driver"
gnu() { ld -static -e _tl_start --gc-sections -z start-stop-gc "$@"; }
# Run a program and record its stdout and exit status as one transcript.
behaviour() {
    status=0
    "$1" > "$1.out" || status=$?
    echo "exit $status" >> "$1.out"
    cat "$1.out"
}

# 1. TypeLisp + C. The C object holds a constructor-free helper, a static
# table reached through a section-relative relocation, and a common symbol.
cat > "$RUN/prog.tl" <<'TL'
(import stdlib.io)
(extern (partial_probe [x : i64]) : i64)
(define (main) : i64
  (io.print "probe {}\n" (partial_probe 5))
  (- (partial_probe 2) 20))
TL
cat > "$RUN/probe.c" <<'C'
long partial_table[4] = {7, 11, 13, 17};
long partial_common;
long partial_probe(long x) {
  partial_common += x;
  return partial_table[x & 3] * x + partial_common;
}
C
"$TL" compile "$RUN/prog.tl" --no-prebuilt-stdlib --stdlib-root stdlib -o "$RUN/prog.s"
"$TL" assemble "$RUN/prog.s" -o "$RUN/prog.o"
mixed=0
for cc in gcc clang; do
    command -v "$cc" >/dev/null 2>&1 || continue
    mixed=$((mixed + 1))
    "$cc" -c -O1 -fno-pic -fno-pie -ffreestanding -fno-stack-protector -fcommon \
        -fcf-protection=none "$RUN/probe.c" -o "$RUN/probe-$cc.o"
    rm -f "$RUN/probe-$cc.a"
    ar crs "$RUN/probe-$cc.a" "$RUN/probe-$cc.o"
    gnu "$RUN/prog.o" "$RUN/probe-$cc.o" -o "$RUN/$cc.orig.gnu"
    "$RUN/driver" "$RUN/prog.o" "$RUN/probe-$cc.a" "$RUN/$cc.orig.internal"
    "$RUN/driver" --relocatable "$RUN/$cc.r.o" "$RUN/prog.o" "$RUN/probe-$cc.o"
    test "$(readelf -h "$RUN/$cc.r.o" | awk '$1 == "Type:" {print $2}')" = REL
    gnu "$RUN/$cc.r.o" -o "$RUN/$cc.part.gnu"
    "$RUN/driver" "$RUN/$cc.r.o" '' "$RUN/$cc.part.internal"
    expected=$(behaviour "$RUN/$cc.orig.gnu")
    test "$expected" = "$(printf 'probe 60\nexit 13')"
    for route in orig.internal part.gnu part.internal; do
        test "$(behaviour "$RUN/$cc.$route")" = "$expected"
    done
done
test "$mixed" -gt 0 || { echo 'partial link: neither gcc nor clang is installed' >&2; exit 1; }
# GCC -g3 signs each .debug_macro group with a local symbol defined in the
# group section itself. The internal final linker takes compiler DWARF only,
# so GNU ld alone final-links this case.
if command -v gcc >/dev/null 2>&1; then
    gcc -g3 -c -O1 -fno-pic -fno-pie -ffreestanding -fno-stack-protector -fcommon \
        -fcf-protection=none "$RUN/probe.c" -o "$RUN/probe-g3.o"
    "$RUN/driver" --relocatable "$RUN/g3.r.o" "$RUN/prog.o" "$RUN/probe-g3.o"
    test "$(readelf -gW "$RUN/probe-g3.o" | grep -c '^COMDAT group section .*\[wm4\.')" = \
        "$(readelf -gW "$RUN/g3.r.o" | grep -c '^COMDAT group section .*\[wm4\.')"
    gnu "$RUN/prog.o" "$RUN/probe-g3.o" -o "$RUN/g3.orig.gnu"
    gnu "$RUN/g3.r.o" -o "$RUN/g3.part.gnu"
    test "$(behaviour "$RUN/g3.orig.gnu")" = "$(printf 'probe 60\nexit 13')"
    test "$(behaviour "$RUN/g3.part.gnu")" = "$(printf 'probe 60\nexit 13')"
fi

# 2. Constructor arrays keep their `.init_array.NNNNN` names and priorities.
if command -v gcc >/dev/null 2>&1; then
    for part in 1 2 3 4; do
        gcc -c -O1 -fno-pic -fno-pie -ffreestanding -fno-stack-protector \
            -fno-asynchronous-unwind-tables -fcf-protection=none -DPART=$part \
            -x c tools/elf-static-oracle/ctor-priority.c.in -o "$RUN/ctor$part.o"
    done
    ar crs "$RUN/ctor.a" "$RUN/ctor4.o"
    "$RUN/driver" --relocatable "$RUN/ctor.o" "$RUN/ctor1.o" "$RUN/ctor2.o" "$RUN/ctor3.o"
    ld -static -e _tl_start --gc-sections "$RUN/ctor.o" "$RUN/ctor.a" -o "$RUN/ctor.gnu"
    "$RUN/driver" "$RUN/ctor.o" "$RUN/ctor.a" "$RUN/ctor.internal"
    "$RUN/ctor.gnu" > "$RUN/ctor.gnu.out"
    "$RUN/ctor.internal" > "$RUN/ctor.internal.out"
    test "$(cat "$RUN/ctor.gnu.out")" = '-:1 -:3 | 5:3 10:2 101:1 200:1 200:2 200:4 65535:1 -:1 -:2 -:3 -:4 | f-:3 f-:1 f200:2 f101:4 f101:1 '
    cmp "$RUN/ctor.gnu.out" "$RUN/ctor.internal.out"
fi

# 3. COMDAT: two copies of one group whose bodies differ, so the winner is
# observable. Partial-link each, then partial-link the partial outputs: both
# groups survive and every final link still keeps the first copy.
for n in 1 2; do
    cat > "$RUN/comdat$n.s" <<ASM
	.text
	.globl	use$n
use$n:
	call	pick
	ret
	.section .text.pick,"axG",@progbits,pick,comdat
	.weak	pick
pick:
	movl	\$$((n * 10)), %eax
	ret
	.section .data.rel.local,"aw",@progbits
	.p2align 3
slot$n:
	.quad	pick
	.quad	.text.pick + 1
	.section .note.GNU-stack,"",@progbits
ASM
    as -mx86-used-note=no "$RUN/comdat$n.s" -o "$RUN/comdat$n.o"
    "$RUN/driver" --relocatable "$RUN/comdat$n.r.o" "$RUN/comdat$n.o"
done
cat > "$RUN/start.s" <<'ASM'
	.text
	.globl	_tl_start
_tl_start:
	call	use2
	movl	%eax, %edi
	movl	$60, %eax
	syscall
	.section .note.GNU-stack,"",@progbits
ASM
as -mx86-used-note=no "$RUN/start.s" -o "$RUN/start.o"
"$RUN/driver" --relocatable "$RUN/nested.o" "$RUN/start.o" "$RUN/comdat1.r.o" "$RUN/comdat2.r.o"
test "$(readelf -gW "$RUN/nested.o" | grep -c '^COMDAT group section .*\[pick\]')" = 2
readelf -SW "$RUN/nested.o" | grep -q '\.note\.GNU-stack'
gnu "$RUN/start.o" "$RUN/comdat1.o" "$RUN/comdat2.o" -o "$RUN/comdat.orig.gnu"
gnu "$RUN/nested.o" -o "$RUN/comdat.part.gnu"
"$RUN/driver" "$RUN/nested.o" '' "$RUN/comdat.part.internal"
test "$(behaviour "$RUN/comdat.orig.gnu")" = 'exit 10'
test "$(behaviour "$RUN/comdat.part.gnu")" = 'exit 10'
test "$(behaviour "$RUN/comdat.part.internal")" = 'exit 10'

# 4. Identical bytes across runs and working directories; rejected inputs
# leave no output behind.
mkdir "$RUN/elsewhere"
(cd "$RUN/elsewhere" && "$RUN/driver" --relocatable again.o ../start.o ../comdat1.r.o ../comdat2.r.o)
cmp "$RUN/nested.o" "$RUN/elsewhere/again.o"
# The public static ELF linker driver's -r route writes the same bytes.
"$TL" build tools/linker-bench/driver.tl --stdlib-root src --stdlib-root stdlib -o "$RUN/static-elf"
"$RUN/static-elf" -r "$RUN/start.o" "$RUN/comdat1.r.o" "$RUN/comdat2.r.o" -o "$RUN/public.o"
cmp "$RUN/nested.o" "$RUN/public.o"
if "$RUN/driver" --relocatable "$RUN/dup.o" "$RUN/comdat1.o" "$RUN/comdat1.o" 2> "$RUN/dup.err"; then
    exit 1
fi
grep -Fq 'duplicate symbol: use1' "$RUN/dup.err"
test ! -e "$RUN/dup.o"
echo 'ELF partial link oracle: ok'
