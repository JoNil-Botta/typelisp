#!/bin/sh
# Exercise the compiler's actual SysV and Win64 integer kernels under Memcheck.
# Only the container format, process entry and calls at that entry are adapted.
set -eu
assembly=$1
target=$2
dir=$3
case $target in
    linux-x86_64) first=%rdi second=%rsi third=%rdx fourth=%rcx ;;
    windows-x86_64) first=%rcx second=%rdx third=%r8 fourth=%r9 ;;
    *) exit 2 ;;
esac
kernel=_tl_stdlib_crypto_p256_secret_stdlib_crypto_p256_secret_
public=_tl_stdlib_crypto_p256_stdlib_crypto_p256_p256_
secret=_tl_stdlib_crypto_secret_stdlib_crypto_secret_
probe=$dir/p256-flow
# Keep direct instructions, local labels and group-entry argument marshalling.
# A new transitive dependency must be reviewed before it can link.
awk -v k="$kernel" -v p="$public" -v s="$secret" '
    /^\.globl / {
        n=$2
        data=(index(n,p)==1 && substr(n,length(p)+1) ~ /^(field_one|b|gx|gy)_limbs$/)
        code=(index(n,k)==1 && substr(n,length(k)+1) ~ /^(canonical_question|(reduce|add|sub|mul|exchange|ladder|complete_add|complete_double|invert_z|multiply)_bang)$/ ||
              index(n,s)==1 && substr(n,length(s)+1) ~ /^(nonzero_mask|mask|select)_u64$/)
        if (data) print ".data"
        if (code) print ".text"
        next
    }
    /^\.section |^\.L_tl_seh_end_/ { data=code=0 }
    data { print; next }
    code && /^    \./ && !/^    \.local / { next }
    code && /^    call tl_abort_thunk\./ {print "    ud2"; next}
    code {print}
' "$assembly" > "$probe.s"
cat >> "$probe.s" <<EOF_ASM
.data
.balign 8
${public}field_modulus:
    .long 0xffffffff,0xffffffff,0xffffffff,0,0,0,1,0xffffffff
${public}order_modulus:
    .long 0xfc632551,0xf3b9cac2,0xa7179e84,0xbce6faad,0xffffffff,0xffffffff,0,0xffffffff
scalar: .zero 31
        .byte 1
# Valgrind memcheck.h MAKE_MEM_UNDEFINED and MAKE_MEM_DEFINED requests.
mark: .quad 0x4d430001,scalar,32,0,0,0
defined: .quad 0x4d430002,answer,1,0,0,0
definedwork: .quad 0x4d430002,work,640,0,0,0
.bss
.balign 16
point: .zero 64
work: .zero 640
answer: .zero 1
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
# The validity and final infinity decisions occur outside the secret schedule.
.macro verify_bool
    movb %al,answer(%rip)
    request defined
    cmpb \$1,answer(%rip)
    jne fail
.endm
.macro derive both,expected
    leaq work(%rip),%rdi
    movl \$80,%ecx
    xorl %eax,%eax
    rep stosq
    leaq work(%rip),$first
    leaq scalar(%rip),$second
    leaq point(%rip),$third
    movq \$\both,$fourth
    call ${kernel}multiply_bang
    verify_bool
    request definedwork
    cmpl \$\expected,work(%rip)
    jne fail
.endm
.globl _start
_start:
    subq \$32,%rsp
    leaq point(%rip),%rdi
    movq ${public}gx_limbs(%rip),%rsi
    movl \$8,%ecx
    rep movsl
    movq ${public}gy_limbs(%rip),%rsi
    movl \$8,%ecx
    rep movsl
    request mark
    leaq scalar(%rip),$first
    call ${kernel}canonical_question
    verify_bool
    derive 0,0xd898c296
    derive 1,0x18a9143c
    xorl %edi,%edi
    jmp finish
fail: movl \$1,%edi
finish:
    movl \$60,%eax
    syscall
EOF_ASM

run_probe() {
    as "$1.s" -o "$1.o" && ld -static "$1.o" -o "$1" || return 1
    valgrind --tool=memcheck --quiet --error-exitcode=97 "$1"
}
run_probe "$probe"
# Independent controls fail only when Memcheck sees the undefined branch
# condition and effective address respectively. Both run the same workload.
for mutation in branch address; do
    awk -v entry="${kernel}multiply_bang:" -v arg="$second" -v mutation="$mutation" '
        {print}
        $0==entry {
            print "    movzbl (" arg "),%eax"
            if (mutation=="branch") print "    testb %al,%al\n    jz 1f\n1:"
            else print "    andl $1,%eax\n    leaq work(%rip),%r10\n    movb (%r10,%rax),%al"
        }
    ' "$probe.s" > "$probe-$mutation.s"
    rc=0
    run_probe "$probe-$mutation" > "$probe-$mutation.log" 2>&1 || rc=$?
    [ "$rc" = 97 ] || { cat "$probe-$mutation.log" >&2; exit 1; }
done
