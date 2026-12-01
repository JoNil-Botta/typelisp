#!/bin/sh
# Audit the public compiler's no-entry assembly on both target ABIs.
set -eu
root=$1
target=$2
assembly=$3

# Each new protocol adapter must opt in with its reviewed repository path.
cd "$root"
importers=$(git grep -lw crypto_curve25519_field -- 'stdlib/*.tl' 'src/*.tl' 'examples/*.tl' 'tools/*.tl' ':!stdlib/crypto_curve25519_field.tl') || {
    status=$?
    [ "$status" -eq 1 ] || exit "$status"
}
expected=$(sed '/^#/d; /^$/d' tests/fixtures/curve25519/importers.expected)
if [ "$importers" != "$expected" ]; then
    printf 'unexpected Curve25519 field importer set:\n%s\nexpected:\n%s\n' "$importers" "$expected" >&2
    exit 1
fi

LC_ALL=C awk -v target="$target" '
# Forward may-taint on the field kernel emitted x86-64 control-flow graph.
# A P argument is a public address/index; S is a secret scalar. All reads
# through operand pointers are secret. Stack locations use entry-relative
# byte offsets. Join is union. Unknown instructions and callees fail closed.
function fail(msg) {
    print FILENAME ":" fun ":" pc ": " msg " [" code[pc] "]" > "/dev/stderr"
    failed=1; exit 1
}
function signature(names, args,    n,a,i) {
    n=split(names,a," ")
    for(i=1;i<=n;i++) sig[a[i]]=args
}
BEGIN {
    prefix="_tl_crypto_curve25519_field_"
    signature("width digit_mask subtraction_bias","P")
    sig["slot"]="PP"
    signature("add_bang subtract_bang","PPP")
    signature("negate_bang carry_bang balance_bang multiply_121665_bang freeze_bang","PP")
    sig["multiply_bang"]="PPPP"; sig["square_bang"]="PPP"
    sig["select_bang"]="PSPP"; sig["swap_bang"]="SPP"
    signature("zero_bang reduction_bit sqrt_minus_one_bang","P")
    sig["equal_mask"]="PPP"
    signature("zero_mask parity_mask unpack_bang decode_rfc7748_bang decode_canonical_bang","PP")
    sig["canonical_mask"]="S"; sig["encode_bang"]="PPP"
    sig["square_times_bang"]="PPPP"
    signature("pow22523_bang invert_or_zero_bang","PPP")
    sig["sqrt_ratio_bang"]="PPPP"
    split(target ~ /windows/ ? "rcx rdx r8 r9" : "rdi rsi rdx rcx", abi," ")
    split("rax rbx rcx rdx rsi rdi rbp r8 r9 r10 r11 r12 r13 r14 r15",regs," ")
    split(target ~ /windows/ ? "rax rcx rdx r8 r9 r10 r11" : "rax rcx rdx rsi rdi r8 r9 r10 r11",volatile," ")
}
function reg(x) {
    sub(/^%/,"",x)
    if(x ~ /^r[0-9]+[dbw]$/) sub(/[dbw]$/,"",x)
    if(x ~ /^e(ax|bx|cx|dx|di|si|bp|sp)$/) sub(/^e/,"r",x)
    if(x ~ /^[abcd]l$/) x="r" substr(x,1,1) "x"
    if(x ~ /^(dil|sil|bpl)$/) x="r" substr(x,1,2)
    if(x !~ /^(r(ax|bx|cx|dx|di|si|bp|sp)|r([89]|1[0-5]))$/) fail("unknown register " x)
    return x
}
function addr(x,    t,r,v) {
    t=x
    while(match(t,/%[[:alnum:]]+/)) {
        r=substr(t,RSTART,RLENGTH); v=v || state[reg(r)]
        t=substr(t,RSTART+RLENGTH)
    }
    return v+0
}
function stackloc(x) {
    if ((sp+int(x))%8) fail("unaligned stack access")
    recorddepth(-(sp+int(x)))
    return "stack" (sp+int(x))
}
function value(x) {
    if(x ~ /^\$/) return 0
    if(x ~ /^%/) return state[reg(x)]+0
    if(x !~ /\(/) fail("unrecognized operand " x)
    if(addr(x)) fail("secret-dependent memory address")
    if(x ~ /^-?[0-9]*\(%rsp\)$/) return state[stackloc(x)]+0
    return 1
}
function writeval(x,v,op) {
    if(x ~ /^%/) {
        if(x ~ /(%[abcd]l|%[ds]il|%bpl|%r[0-9]+[bw])$/) v=(v || state[reg(x)])
        state[reg(x)]=v; return
    }
    if(x !~ /\(/ || addr(x)) fail("invalid or secret-dependent store address")
    if(x ~ /^-?[0-9]*\(%rsp\)$/) {
        if(op !~ /q$/) fail("unsupported partial stack store")
        state[stackloc(x)]=v
    }
}
function edge(n,    k,b,change,key) {
    if(n<1 || n>last) fail("edge outside extracted body")
    if(n in depth && depth[n]!=sp) fail("inconsistent stack pointer")
    if(!(n in depth)) {depth[n]=sp; change=1}
    for(k in state) if(state[k] && !marked[n,k]) {saved[n]=saved[n] " " k; marked[n,k]=1; change=1}
    if(change && !queued[n]) {queue[++tail]=n; queued[n]=1}
}
function recorddepth(bytes) {
    if(bytes>localdepth[fun]) localdepth[fun]=bytes
}
function calltree(f,    i,parts,d,best) {
    if(f in totaldepth) return totaldepth[f]
    if(visiting[f]) fail("recursive field call")
    visiting[f]=1; best=localdepth[f]
    for(i in calls) {
        split(i,parts,SUBSEP)
        if(parts[1]!=f) continue
        d=calls[i]+calltree(parts[2])
        if(d>best) best=d
    }
    visiting[f]=0
    return totaldepth[f]=best
}
function publicresult(name) {
    return name ~ /^(width|digit_mask|subtraction_bias|slot|decode_rfc7748_bang)$/
}
function checkcall(name,op,    args,i,key,ret,gap) {
    if(name ~ /^tl_abort_thunk\./ || name==".L_tl_abort_tl_shift_abort_at") return -1
    if(index(name,prefix)==1) {
        key=substr(name,length(prefix)+1)
        if(!(key in sig)) fail("unreviewed callee " name)
        gap=-sp+(op=="call" ? 8 : 0)
        if(!((fun SUBSEP key) in calls) || gap>calls[fun,key]) calls[fun,key]=gap
        args=sig[key]
        ret=!publicresult(key)
    } else if(name ~ /^_tl_(stdlib_)?crypto_secret_stdlib_crypto_secret_(select_u64|mask_u64|nonzero_mask_u64)$/) {
        return 1  # audited by crypto-secret gate
    } else fail("unexpected external call " name)
    for(i=1;i<=length(args);i++)
        if(substr(args,i,1)=="P" && state[abi[i]]) fail("secret supplied for public argument " i " to " key)
    return ret
}
function analyze(    i,k,op,ops,n,a,d,v,ret,t) {
    if(!last || (last==1 && code[1]=="ret")) fail("empty body")
    if(seen[fun]++) fail("duplicate symbol")
    delete marked; delete saved; delete depth; delete queued; delete queue; delete state
    for(i in regs) state[regs[i]]=1
    for(i=1;i<=length(sig[fun]);i++) state[abi[i]]=(substr(sig[fun],i,1)=="S")
    state["flags"]=1; sp=tail=0
    # Stack slots can retain earlier calls’ secrets. Pre-taint the finite
    # frame interval before propagating stores and joins.
    frame=128
    for(k=1;k<=last;k++) {
        if(code[k] ~ /^subq \$[0-9]+, %rsp$/) frame+=int(substr(code[k],7))
        if(code[k] ~ /^pushq /) frame+=8
    }
    for(k=-frame;k<=32;k+=8) state["stack" k]=1
    edge(1)
    for(i=1;i<=tail;i++) {
        pc=queue[i]; queued[pc]=0; sp=depth[pc]; delete state
        n=split(saved[pc],a," "); for(k=1;k<=n;k++) state[a[k]]=1
        t=code[pc]; op=t; sub(/ .*/,"",op)
        sub(/^[^ ]+ */, "",t); n=split(t,a,/, /); d=a[n]
        if(op=="ret") {
            if(publicresult(fun) && state["rax"]) fail("secret pointer or metadata result")
            continue
        }
        if(op ~ /^j/) {
            if(op!="jmp" && state["flags"]) fail("secret-dependent branch")
            if(d in label) edge(label[d])
            else if(op=="jmp") {
                ret=checkcall(d,op)
                if(publicresult(fun) && ret>0) fail("secret tail result")
            }
            else fail("unknown branch target")
            if(op=="jmp") continue
        } else if(op=="call") {
            ret=checkcall(d,op)
            if(ret<0) continue
            for(k in volatile) state[volatile[k]]=1
            state["rax"]=ret; state["flags"]=1
        } else if(op=="pushq") {
            v=value(d); sp-=8; state["stack" sp]=v
        } else if(op=="popq") {
            writeval(d,state["stack" sp]+0,op); sp+=8
        } else if(op=="leaq") writeval(d,addr(a[1]),op)
        else if(op ~ /^mov(q|l|b|zbl)$/) writeval(d,value(a[1]),op)
        else if(op ~ /^(cmp|test)q$/) state["flags"]=(value(d)+value(a[1])>0)
        else if(op ~ /^(addq|subq|and[ql]|orq|xor[ql]|sh[lr]q|imulq|negq|notq)$/) {
            v=value(a[1])
            if(n>=2) v=(v+value(a[2])>0)
            if(op ~ /^xor/ && n==2 && a[1]==d) v=0
            if(d=="%rsp") {
                if(op !~ /^(subq|addq)$/ || a[1] !~ /^\$[0-9]+$/) fail("dynamic frame")
                sp+=(op=="subq"?-1:1)*substr(a[1],2)
            } else writeval(d,v,op)
            if(op ~ /^sh/ && value(a[1])) fail("secret shift count")
            if(op ~ /^sh/) state["flags"]=(state["flags"] || v)
            else if(op!="notq") state["flags"]=v
        } else fail("unreviewed instruction")
        recorddepth(-sp)
        edge(pc+1)
    }
}
function finish() {
    if(fun!="") analyze()
    fun=""; last=0; delete label; delete code
}
/^_tl_crypto_curve25519_field_stdlib_crypto_curve25519_field_width:$/ {prefix="_tl_crypto_curve25519_field_stdlib_crypto_curve25519_field_"}
$0 ~ ("^" prefix "[a-z0-9_]+:$") {
    finish()
    name=substr($0,length(prefix)+1); sub(/:$/,"",name)
    if(name in sig) fun=name
    next
}
fun!="" && (/^[[:space:]]*\.(size|seh_endproc|globl)( |$)/ || /^\.section / || /^_tl_/) {finish(); next}
fun!="" && /^[.a-zA-Z0-9_][^ ]*:$/ {name=$0; sub(/:$/,"",name); label[name]=last+1; next}
fun!="" && /^[[:space:]]*[[:alpha:]]/ {
    instr=$0; sub(/^[[:space:]]+/,"",instr); gsub(/[[:space:]]+/," ",instr)
    code[++last]=instr
}
END {
    if(!failed) {
        finish()
        for(name in sig) if(!(name in seen)) fail("missing " name)
        # Existing tree! gate verifies at least these depths below the call.
        for(name in sig) {
            depthbytes=calltree(name)
            if(depthbytes>(target ~ /windows/ ? 5360 : 5144)) fail("kernel exceeds tree scrub window")
            if(report) print name, depthbytes
        }
    }
}
' "$assembly"
