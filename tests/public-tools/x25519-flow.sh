#!/bin/sh
# Run the emitted callback, its ABI trampoline and field callees under
# Memcheck. The Linux probe supplies the target's internal calling convention.
set -eu
asm=$1 target=$2 dir=$3 opt=$4
case $target in
    linux-x86_64) work=%rsi extra=%rdx scalar=%rcx peer=%r8 out=%r9 floor=5144 ;;
    windows-x86_64) work=%rdx extra=%r8 scalar=%r9 peer=%rsi out=%rdi floor=5360 ;;
    *) exit 2 ;;
esac
kernel=_tl___tl_lambda_crypto_x25519_stdlib_crypto_x25519_derive_bang_0
entry=.L_tl_fn_entry___tl_lambda_crypto_x25519_u2etl_colon_colonstdlib_u2ecrypto_x25519_slashderive_bang_0
field=_tl_stdlib_crypto_curve25519_field_stdlib_crypto_curve25519_field_
secret=_tl_stdlib_crypto_secret_stdlib_crypto_secret_
probe=$dir/x25519-flow
# Extract only the fixed arithmetic vocabulary. Unknown callees cannot link.
# Bound the retired call tree including pushes, call return addresses and
# red-zone locals. Charge a full caller frame even for a tail jump.
awk -v k="$kernel" -v e="$entry" -v f="$field" -v s="$secret" -v floor="$floor" -v opt="$opt" '
function fail(m) { print m > "/dev/stderr"; failed=1; exit 1 }
function depth(n,   i,subdepth,best) {
    if (!(n in body)) fail("missing callback callee " n)
    if (n in cache) return cache[n]
    if (visiting[n]) fail("recursive ladder")
    visiting[n]=1
    best=red[n]
    for (i=1;i<=edges[n];i++) {
        subdepth=8+depth(child[n,i]); if(subdepth>best) best=subdepth
    }
    visiting[n]=0
    return cache[n]=frame[n]+best
}
/^[[:space:]]*\.(section|size|pushsection|seh_endproc)( |$)|^\.L_tl_seh_end_/ {name=""}
/^[_\.][^ ]*:$/ {
    n=$0; sub(/:$/,"",n)
    if (n==e || n==k ||
        (index(n,f)==1 && substr(n,length(f)+1) ~ /^(width|digit_mask|subtraction_bias|reduction_bit|zero_mask|(mask_digits|balance|add|subtract|carry|multiply|square|multiply_121665|freeze|swap|zero|unpack|decode_rfc7748|encode|square_times|pow22523|invert_or_zero)_bang)$/) ||
        (index(n,s)==1 && substr(n,length(s)+1) ~ /^(wipe_words_bang|(mask|select|nonzero_mask)_u64)$/)) {
        name=n; print ".text"; print; next
    }
    if (n ~ /^_tl_/) name=""
}
!name || /^    \./ {next}
/^    call (tl_abort_thunk\.|\.L_tl_abort_tl_shift_abort_at$)/ {print "    ud2"; next}
/^    (call|jmp) / {
    if ($2 ~ /^\*/) fail("indirect edge in ladder " name)
    if ($1=="call" || $2 ~ /^_tl_/) child[name,++edges[name]]=$2
}
name==k && /^\.Lf[0-9]+_while_body\.[0-9]+:$/ { print; print "    incq rounds(%rip)"; loops++; next }
name==k && $1=="call" {
    if($2==f "swap_bang") swaps++
    if($2==f "invert_or_zero_bang") inverted++
    if(inverted && $2==f "multiply_bang") finalmul++
}
/^    (idiv|div|syscall)/ {fail("unexpected instruction " $0)}
/^    pushq / {frame[name]+=8}
/^    subq \$[0-9]+, %rsp$/ {frame[name]+=substr($2,2,length($2)-2)+0}
/^    [^#].*, %rsp$/ && !/^    (subq|addq) \$[0-9]+, %rsp$/ && !/^    movq %rbp, %rsp$/ {fail("unknown frame adjustment " $0)}
{
    if (match($0,/-[0-9]+\(%rsp\)/)) {
        offset=-int(substr($0,RSTART,RLENGTH))
        if(offset>red[name]) red[name]=offset
    }
    if ($0 ~ /^    [[:alpha:]]/) body[name]++
    print
}
END {
    if(failed) exit 1
    if (loops!=1 || inverted!=1 || finalmul!=1 || swaps!=(opt==1 ? 4 : 2))
        fail("unreviewed ladder schedule")
    d=8+depth(e)
    if (!body[k] || d>floor) fail("uncovered field callback depth " d)
    print "# retired callback depth " d
}' "$asm" > "$probe.s"
cat >> "$probe.s" <<EOF_PROBE
.data
.balign 8
inputs: .byte 0x70,0x07,0x6d,0x0a,0x73,0x18,0xa5,0x7d,0x3c,0x16,0xc1,0x72,0x51,0xb2,0x66,0x45
        .byte 0xdf,0x4c,0x2f,0x87,0xeb,0xc0,0x99,0x2a,0xb1,0x77,0xfb,0xa5,0x1d,0xb9,0x2c,0x6a
u:      .byte 9
        .zero 31
want:   .byte 0x85,0x20,0xf0,0x09,0x89,0x30,0xa7,0x54,0x74,0x8b,0x7d,0xdc,0xb4,0x3e,0xf7,0x5a
        .byte 0x0d,0xbf,0x3a,0x0d,0x26,0x38,0x1a,0xf4,0xeb,0xa4,0xa9,0x8e,0xaa,0x9b,0x4e,0x6a
.balign 8
handles: .quad words+1040,words+1120,words+1200,words+1280
mark:    .quad 0x4d430001,inputs,32,0,0,0
define:  .quad 0x4d430002,answer,32,0,0,0
.bss
.balign 16
words: .zero 1360
answer: .zero 32
rounds: .quad 0
.text
.macro request arg
    leaq \arg(%rip),%rax
    xorl %edx,%edx
    rolq \$3,%rdi
    rolq \$13,%rdi
    rolq \$61,%rdi
    rolq \$51,%rdi
    xchgq %rbx,%rbx
.endm
.globl _start
_start:
    request mark
    call run
    leaq answer(%rip),%rsi
    leaq want(%rip),%rdi
    movl \$32,%ecx
    repe cmpsb
    jne fail
    movb \$0,u(%rip)
    call run
    leaq answer(%rip),%rdi
    movl \$32,%ecx
    xorl %eax,%eax
    repe scasb
    jne fail
    xorl %edi,%edi
    jmp done
fail: movl \$1,%edi
done: movl \$60,%eax
    syscall
run:
    movq \$0,rounds(%rip)
    subq \$40,%rsp
    leaq words(%rip),$work
    leaq handles(%rip),$extra
    leaq inputs(%rip),$scalar
    leaq u(%rip),$peer
    leaq answer(%rip),$out
    call $entry
    addq \$40,%rsp
    request define
    cmpq \$255,rounds(%rip)
    jne fail
    ret
EOF_PROBE
as "$probe.s" -o "$probe.o"
ld -static "$probe.o" -o "$probe"
valgrind --tool=memcheck --quiet --error-exitcode=97 "$probe"
# Prove the scalar is marked undefined by introducing a branch on its high
# byte before taking the exact same path. A clean run here invalidates the probe.
awk -v e="$entry:" -v arg="$scalar" '
    {print}
    $0==e {print "    testb $1,1(" arg ")\n    jz 1f\n1:"}
' "$probe.s" > "$probe-control.s"
as "$probe-control.s" -o "$probe-control.o"
ld -static "$probe-control.o" -o "$probe-control"
rc=0
valgrind --tool=memcheck --quiet --error-exitcode=97 "$probe-control" > "$probe-control.log" 2>&1 || rc=$?
[ "$rc" = 97 ] && grep -q "Conditional jump" "$probe-control.log"
