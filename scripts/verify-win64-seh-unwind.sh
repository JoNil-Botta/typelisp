#!/usr/bin/env sh
set -eu

# verify-win64-seh-unwind.sh - Windows unwind descriptions of rbp-framed
# prologues (#7564). Needs a Windows host with clang, lld-link and
# llvm-readobj and llvm-objdump.
#
# 1. Savereg oracle. src/tests/compiler_backend_seh_savereg_fixture.tl emits
#    framed prologues through the backend's own entry and save splice. The
#    unwind rows the assembler encodes (near and far GP saves, XMM saves, a
#    probed allocation, no frame register) must equal
#    tests/fixtures/win64-seh/savereg-oracle.expected.
# 2. Virtual unwind. tests/fixtures/win64-seh/win64_seh_unwind.tl at
#    --opt-level 2 must keep seh-victim-framed as a described rbp frame and
#    seh-victim-fpo as a push prologue, and seh-victim-anchored must reach the
#    probe through a cold %rbp-anchored frame below 1 KiB (UWOP_SET_FPREG).
#    Linked with driver.s.in, its probe
#    unwinds through each victim with RtlVirtualUnwind and must recover every
#    nonvolatile register the driver seeded, and the driver's %rsp and %rip.
# 3. Direct builds. Check the linked ordinary and bounds-failure return PCs
#    with RtlVirtualUnwind, without taking a failing branch.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

. "$ROOT/scripts/lib-gate.sh"
. "$ROOT/scripts/lib-pe-resources.sh"

case "$(uname -s)" in
    MINGW* | MSYS* | CYGWIN*) ;;
    *) fail "win64 SEH unwind verification needs a Windows host" ;;
esac

gate_compiler
gate_compiler_absolute
gate_require_compiler

for tool in clang lld-link llvm-readobj llvm-objdump cygpath; do
    command -v "$tool" >/dev/null 2>&1 \
        || fail "win64 SEH unwind verification requires $tool"
done

FIXTURES="$ROOT/tests/fixtures/win64-seh"
WORK="$ROOT/target/win64-seh-unwind-verify"
rm -rf "$WORK"
mkdir -p "$WORK"

# Each function's name, then its frame register and unwind codes. A function
# without a symbol of its own keeps its `+0x...` offset, so it never merges
# into the rows of the symbol before it.
unwind_rows() {
    llvm-readobj --unwind "$1" | tr -d '\r' | sed -n \
        -e 's/^ *StartAddress: \(.*[^ ]\) *(0x[0-9A-Fa-f]*)$/\1/p' \
        -e 's/^ *\(FrameRegister: .*\)/\1/p' \
        -e 's/^ *\(0x[0-9A-F]*: .*\)/\1/p'
}

# The rows of function $2 in rows file $1.
function_rows() {
    awk -v name="$2" '
        /^0x/ || /^FrameRegister:/ { if (on) print; next }
        { on = ($0 == name) }
    ' "$1"
}

count_rows() {
    printf '%s\n' "$1" | grep -c "$2" || true
}

"$COMPILER" run src/tests/compiler_backend_seh_savereg_fixture.tl \
    --stdlib-root "$ROOT/stdlib" \
    --stdlib-root "$ROOT/src" \
    -- "$WORK/oracle.s"
clang --target=x86_64-pc-windows-msvc -c "$WORK/oracle.s" -o "$WORK/oracle.obj"
unwind_rows "$WORK/oracle.obj" > "$WORK/oracle.rows"
# A Windows checkout may give the expected file CRLF line endings.
tr -d '\r' < "$FIXTURES/savereg-oracle.expected" > "$WORK/oracle.expected"
diff -u "$WORK/oracle.expected" "$WORK/oracle.rows" \
    || fail "win64 SEH savereg oracle rows differ from tests/fixtures/win64-seh/savereg-oracle.expected"
"$COMPILER" assemble "$WORK/oracle.s" -o "$WORK/oracle-typelisp.obj" --target windows-x86_64
unwind_rows "$WORK/oracle-typelisp.obj" > "$WORK/oracle-typelisp.rows"
diff -u "$WORK/oracle.rows" "$WORK/oracle-typelisp.rows" \
    || fail "TypeLisp and clang disagree on savereg unwind actions"
echo "win64 SEH savereg oracle rows match"

# Closed executable emission may share instructions inside cold function
# bodies. The shared run is a leaf and its callers retain their unwind rows.
"$COMPILER" compile tests/integration/c60_cold_opt.tl \
    --target windows-x86_64 \
    --opt-level 2 \
    --stdlib-root "$ROOT/stdlib" \
    --no-prebuilt-stdlib \
    --cfg closed-executable-image \
    -o "$WORK/cold-outline.s"
grep -q '^    call _tl_outline_' "$WORK/cold-outline.s" \
    || fail "closed Win64 executable did not outline cold instructions"
"$COMPILER" assemble "$WORK/cold-outline.s" -o "$WORK/cold-outline.obj" --target windows-x86_64
llvm-readobj --unwind "$WORK/cold-outline.obj" > "$WORK/cold-outline.unwind"
grep -q 'StartAddress: _tl_c60_cold_opt_cold_shared_a ' "$WORK/cold-outline.unwind" \
    || fail "outlined cold function has no Win64 unwind row"
echo "closed Win64 executable outlined cold instructions and retained unwind rows"

"$COMPILER" compile "$FIXTURES/win64_seh_unwind.tl" \
    --target windows-x86_64 \
    --opt-level 2 \
    --stdlib-root "$ROOT/stdlib" \
    --no-prebuilt-stdlib \
    -o "$WORK/fixture.s"
cp "$FIXTURES/driver.s.in" "$WORK/driver.s"
"$COMPILER" assemble "$WORK/fixture.s" -o "$WORK/fixture.obj" --target windows-x86_64
clang --target=x86_64-pc-windows-msvc -c "$WORK/driver.s" -o "$WORK/driver.obj"
unwind_rows "$WORK/fixture.obj" > "$WORK/fixture.rows"

framed=$(function_rows "$WORK/fixture.rows" 'tl_seh_victim_framed$typelisp')
fpo=$(function_rows "$WORK/fixture.rows" 'tl_seh_victim_fpo$typelisp')
printf 'seh-victim-framed:\n%s\nseh-victim-fpo:\n%s\n' "$framed" "$fpo"
[ "$(count_rows "$framed" '^FrameRegister: -$')" -eq 1 ] \
    && [ "$(count_rows "$framed" 'SET_FPREG')" -eq 0 ] \
    && [ "$(count_rows "$framed" 'PUSH_NONVOL reg=RBP$')" -eq 1 ] \
    && [ "$(count_rows "$framed" 'SAVE_NONVOL reg=')" -ge 2 ] \
    && [ "$(count_rows "$framed" 'SAVE_XMM128 reg=XMM6,')" -eq 1 ] \
    || fail "seh-victim-framed is not a described rbp frame with GP and XMM saves"
[ "$(count_rows "$fpo" '^FrameRegister: -$')" -eq 1 ] \
    && [ "$(count_rows "$fpo" 'PUSH_NONVOL reg=')" -ge 1 ] \
    && [ "$(count_rows "$fpo" 'SAVE_NONVOL')" -eq 0 ] \
    && [ "$(count_rows "$fpo" 'SET_FPREG')" -eq 0 ] \
    || fail "seh-victim-fpo is not a push prologue"
# A cold frame of 128..1023 bytes anchored at %rbp = %rsp + A.
anchored=$(function_rows "$WORK/fixture.rows" '_tl_win64_seh_unwind_seh_anchored_frame')
printf 'seh-anchored-frame:\n%s\n' "$anchored"
anchored_alloc=$(printf '%s\n' "$anchored" | sed -n 's/.*ALLOC_[A-Z]* size=\([0-9]*\)$/\1/p')
[ "$(count_rows "$anchored" '^FrameRegister: RBP ')" -eq 1 ] \
    && [ "$(count_rows "$anchored" 'SET_FPREG reg=RBP, offset=')" -eq 1 ] \
    && [ "$(count_rows "$anchored" 'PUSH_NONVOL reg=RBP$')" -eq 1 ] \
    && [ "$(count_rows "$anchored" 'ALLOC_')" -eq 1 ] \
    && [ "$anchored_alloc" -ge 128 ] && [ "$anchored_alloc" -le 1023 ] \
    || fail "seh-anchored-frame is not a described %rbp-anchored frame of 128..1023 bytes"

# Small Platform leaf entries share the driver's RSI/RDI preservation frame
# (8-byte alignment frame; the Internal body reserves no shadow space, #8438).
bridge=$(function_rows "$WORK/fixture.rows" '__tl$c_entry')
[ "$(count_rows "$bridge" 'ALLOC_SMALL size=8$')" -eq 1 ] \
    && [ "$(count_rows "$bridge" 'PUSH_NONVOL reg=RSI$')" -eq 1 ] \
    && [ "$(count_rows "$bridge" 'PUSH_NONVOL reg=RDI$')" -eq 1 ] \
    || fail "shared Platform frame does not describe RSI/RDI saves"
for entry in tl_seh_victim_framed tl_seh_victim_fpo; do
    awk -v entry="$entry" '
        $0 == entry ":" {
            found = 1
            if (getline <= 0 || $0 != "    leaq " entry "$typelisp(%rip), %r11") exit 1
            if (getline <= 0 || $0 != "    jmp __tl$c_entry") exit 1
        }
        END { if (!found) exit 1 }
    ' "$WORK/fixture.s" || fail "$entry is not a stack-neutral leaf into the shared Platform frame"
done

# The driver's default manifest (scripts/lib-pe-resources.sh).
pe_manifest_res "$WORK" || fail "cannot write the default manifest"
lld-link -NOLOGO \
    "$(cygpath -aw "$WORK/fixture.obj")" \
    "$(cygpath -aw "$WORK/manifest.res")" \
    "$(cygpath -aw "$WORK/driver.obj")" \
    "-OUT:$(cygpath -aw "$WORK/fixture.exe")" \
    -SUBSYSTEM:CONSOLE -ENTRY:_tl_start -NODEFAULTLIB kernel32.lib ntdll.lib
status=0
"$WORK/fixture.exe" < /dev/null > "$WORK/run.out" 2>&1 || status=$?
cat "$WORK/run.out"
[ "$status" -eq 0 ] \
    && grep -q '^framed mismatch=0 ' "$WORK/run.out" \
    && grep -q '^fpo mismatch=0 ' "$WORK/run.out" \
    && grep -q '^anchored mismatch=0 ' "$WORK/run.out" \
    || fail "virtual unwind through the win64 SEH fixture did not recover the seeded registers (exit $status)"
echo "win64 SEH virtual unwind recovered every seeded register"

# Derive stack depth and GP save order from LLVM disassembly, following
# jae over the success epilogue. Compare the depth with LLVM's unwind
# report before asking Windows to recover the caller and register values.
guarded_calls() {
    llvm-readobj --unwind "$1" > "$1.unwind"
    llvm-objdump -d --no-show-raw-insn --no-print-imm-hex "$1" > "$1.dis"
    awk '
        BEGIN {
            reg["%rbx"]=3; reg["%rbp"]=5; reg["%rsi"]=6; reg["%rdi"]=7
            for (i=12; i<=15; i++) reg["%r" i]=i
        }
        { sub(/\r$/, "") }
        NR == FNR {
            gsub(/[()]/, "")
            if ($1 == "StartAddress:") { fn=tolower($NF); start[fn]=1 }
            if ($1 == "EndAddress:") stop[tolower($NF)]=1
            if ($2 == "PUSH_NONVOL") seh[fn]+=8
            if ($2 ~ /^ALLOC_/) seh[fn]+=substr($3, 6)+0
            next
        }
        $1 ~ /^[0-9a-f]+:$/ {
            sub(/^0+/, "", $1)
            pc = "0x" substr($1, 1, length($1)-1)
            if (pc in stop) entry=""
            if (pc in start) entry=pc
            if ($2 == "callq") called[$3]=1
            addr[++n]=pc; at[pc]=n; owner[n]=entry
            op[n]=$2; arg[n]=$3; dest[n]=$4
            if ($2 == "jae" && op[n-1] == "cmpq" && arg[n-1] ~ /^\$[23],$/)
                guard[n]=(arg[n-1] == "$2,")
        }
        function require(ok, why) {
            if (!ok) { print "guarded PE", pc, why > "/dev/stderr"; exit 1 }
        }
        function check(branch, located,    i, pushes, alloc, saved, ordinary, taken, target, depth) {
            pc=addr[branch]
            entry=owner[branch]
            require(entry in called, "guard outside a called function")
            for (i=at[entry]; owner[i] == entry; i++) {
                if (i == branch) {
                    i=at[arg[i]]
                    require(i > branch && owner[i] == entry, "missing guard target")
                    taken=1
                }
                pc=addr[i]
                if (op[i] == "pushq") {
                    require(!alloc && (arg[i] in reg), "unexpected push")
                    saved=saved " " reg[arg[i]]; pushes++
                } else if (op[i] == "subq" && dest[i] == "%rsp" && arg[i] ~ /^\$[0-9]+,$/) {
                    alloc+=substr(arg[i], 2)+0
                } else if (op[i] == "callq") {
                    depth=8*pushes+alloc
                    require(depth % 16 == 8 && owner[i+1] == entry, "alignment or coverage")
                    require(depth == seh[entry], "actual " depth " vs SEH " seh[entry] " at " addr[i+1])
                    target=arg[i]
                    require(target ~ /^0x/, "expected a direct call")
                    print addr[i+1], depth, (taken && located), saved
                    if (!taken) {
                        require(!ordinary && (!add || add == target), "different ordinary calls")
                        add=target; ordinary=1
                    } else {
                        require(op[i+1] == "ud2", "missing abort trap")
                        if (located) {
                            require(ordinary, "missing idx0 call")
                            site=target; idx0++
                        } else {
                            require(alloc >= 32 && (!plain || plain == target), "plain guard home or target")
                            plain=target
                            if (ordinary) caller++; else idx++
                        }
                        return
                    }
                } else {
                    require(op[i] !~ /^(j|pop|push|leave|enter|ret)/ && dest[i] !~ /^%[er]sp$/,
                            "unexpected control or stack change")
                }
            }
            require(0, "missing guard call")
        }
        END {
            for (b in guard) check(b, guard[b])
            require(idx0 == 1 && idx == 1 && caller == 1 && plain != site && add != plain && add != site,
                    "expected three distinct guards")
        }
    ' "$1.unwind" "$1.dis" > "$1.pcs" || fail "cannot identify guarded calls in $1"
}

# Direct executable emission reaches MIR. compile + assemble does not.
for level in 1 2; do
    for route in source prebuilt; do
        image="$WORK/guarded-$level-$route.exe"
        if [ "$route" = source ]; then
            set -- --no-prebuilt-stdlib
            cache=miss
        else
            set -- --sysroot "$(dirname -- "$COMPILER")"
            cache=hit
        fi
        "$COMPILER" build "$FIXTURES/guarded.tl" --target windows-x86_64 \
            --opt-level "$level" --stdlib-root "$ROOT/stdlib" "$@" \
            --message-format json-telemetry -o "$image" > "$image.events" \
            || { cat "$image.events" >&2; fail "guarded build failed"; }
        grep -q '"tool":"typelisp-static-pe-v1","exit_code":0' "$image.events" &&
            grep -q '"cache":"prebuilt-stdlib".*"result":"'"$cache"'"' "$image.events" \
            || fail "expected closed PE with $route stdlib"
        status=0
        "$image" || status=$?
        [ "$status" = 28 ] || fail "$image index 0 returned $status"
        status=0
        "$image" one || status=$?
        [ "$status" = 42 ] || fail "$image index 1 returned $status"
        guarded_calls "$image"
        while read -r pc depth located saved; do
            echo "$image return $pc depth $depth located $located saved $saved"
            "$image" "$((pc))" "$depth" "$located" $saved \
                || fail "$image unwind at $pc failed (exit $?)"
        done < "$image.pcs"
    done
done
