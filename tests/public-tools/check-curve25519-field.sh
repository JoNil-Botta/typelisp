#!/bin/sh
# Audit the public compiler's no-entry assembly on both target ABIs.
set -eu
root=$1
target=$2
assembly=$3

# Each new protocol adapter must opt in with its reviewed repository path.
cd "$root"
importers=$(git grep -lw crypto_curve25519_field -- 'stdlib/*.tl' 'src/*.tl' 'examples/*.tl' 'tools/*.tl' ':!stdlib/crypto_curve25519_field.tl' ':!src/compiler_embedded_stdlib_payload.tl') || {
    status=$?
    [ "$status" -eq 1 ] || exit "$status"
}
expected=$(sed '/^#/d; /^$/d' tests/fixtures/curve25519/importers.expected)
if [ "$importers" != "$expected" ]; then
    printf 'unexpected Curve25519 field importer set:\n%s\nexpected:\n%s\n' "$importers" "$expected" >&2
    exit 1
fi

# Every declaration is language-visible. Check the actual member names, even
# for a reviewed path, a renamed module, a selected import or a function value.
check_api() {
    LC_ALL=C awk '
    BEGIN {
        module="stdlib.crypto_curve25519_field"
        aliases[module]=aliases["crypto_curve25519_field"]=1
        n=split("FieldWorkspace Tight Loose CanonicalAdmission left right result-slot loose-result with-public-field! with-public-field-wide! with-secret-field! with-secret-field-quad! with-secret-field-wide! secret-wide-bytes add! subtract! negate! carry! multiply! square! multiply-121665! freeze! select! swap! equal-mask zero-mask parity-mask encode! decode-canonical! canonical-mask decode-rfc7748! invert-or-zero! sqrt-ratio! zero!", names)
        for(i=1;i<=n;i++) allowed[names[i]]=1
    }
    # Module imports are formatted on one line. Reject any other bare use
    # of the module name below so an unrecognized alias cannot go unchecked.
    /^[[:space:]]*\(import[[:space:]]+(stdlib\.)?crypto_curve25519_field([[:space:]]+as[[:space:]]+[^()[:space:];]+)?\)[[:space:]]*(;.*)?$/ {
        sub(/;.*/,""); gsub(/[()]/," ")
        if(NF==4) aliases[$4]=1
        next
    }
    {
        # Inspect symbol tokens conservatively, including quoted names.
        gsub(/[^[:alnum:]_.*+!?<>=&%\/-]+/," ")
        for(i=1;i<=NF;i++) {
            if($i==module || $i=="crypto_curve25519_field") {
                print "unrecognized field module import" > "/dev/stderr"; exit 1
            }
            if(index($i,".")) uses[$i]=1
        }
    }
    END {
        for(t in uses) for(alias in aliases) if(index(t,alias ".")==1) {
            if(!(substr(t,length(alias)+2) in allowed)) {
                print "unreviewed field API: " t > "/dev/stderr"; exit 1
            }
        }
    }
    ' "$@"
}
for importer in $importers; do check_api "$importer"; done
check_api tests/integration/curve25519_field.tl
for forbidden in 'adapter.slot' 'adapter.with-field-storage!' 'stdlib.crypto_curve25519_field.unpack!' 'stdlib.crypto_curve25519_field.*'; do
    if printf '(import crypto_curve25519_field as adapter)\n%s\n' "$forbidden" |
        check_api 2>/dev/null; then
        echo "accepted internal field API: $forbidden" >&2
        exit 1
    fi
done

audit() {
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
    sig["mask_digits_bang"]="PS"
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
    split("rax rbx rcx rdx rsi rdi rbp r8 r9 r10 r11 r12 r13 r14 r15 xmm4 xmm5",regs," ")
    split(target ~ /windows/ ? "rax rcx rdx r8 r9 r10 r11 xmm4 xmm5" : "rax rcx rdx rsi rdi r8 r9 r10 r11 xmm4 xmm5",volatile," ")
}
function gpr64(x) {
    return x ~ /^%(r(ax|bx|cx|dx|di|si|bp|sp)|r([89]|1[0-5]))$/
}
function parkxmm(x) {
    return x ~ /^%xmm[45]$/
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
# Only canonical decimal displacements have a modeled byte offset.
function directstack(x) {
    return x ~ /^(0|-?[1-9][0-9]*)?\(%rsp\)$/
}
function stackloc(x) {
    if ((sp+int(x))%8) fail("unaligned stack access")
    if (sp+int(x) < -frame || sp+int(x) > 32) fail("stack access outside modeled frame")
    recorddepth(-(sp+int(x)))
    return "stack" (sp+int(x))
}
function invalidate(low,high,    k) {
    for(k=low;k<=high;k+=8) state["stack" k]=1
}
function value(x) {
    if(x ~ /^\$/) return 0
    if(x ~ /^%/) return state[reg(x)]+0
    if(x !~ /\(/) fail("unrecognized operand " x)
    if(addr(x)) fail("secret-dependent memory address")
    if(directstack(x)) return state[stackloc(x)]+0
    return 1
}
function writeval(x,v,op) {
    if(x ~ /^%/) {
        if(reg(x)=="rsp") fail("unsupported stack pointer write")
        if(x ~ /(%[abcd]l|%[ds]il|%bpl|%r[0-9]+[bw])$/) v=(v || state[reg(x)])
        state[reg(x)]=v; return
    }
    if(x !~ /\(/ || addr(x)) fail("invalid or secret-dependent store address")
    if(directstack(x)) {
        if(op !~ /q$/) fail("unsupported partial stack store")
        if (sp+int(x)>=0) fail("store outside private frame")
        state[stackloc(x)]=v
    } else if(frameAlias) {
        # An unknown pointer can overwrite any byte of an address-taken frame.
        invalidate(-frame,32)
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
        # No interprocedural alias summaries: a callee that materializes
        # rsp could use it to reach storage owned by this caller.
        if(addressTaken[parts[2]]) fail("callee with unbounded stack aliases: " parts[2])
        d=calls[i]+calltree(parts[2])
        if(d>best) best=d
    }
    visiting[f]=0
    return totaldepth[f]=best
}
function publicresult(name) {
    return name ~ /^(width|digit_mask|subtraction_bias|decode_rfc7748_bang)$/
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
function mark_all_volatile(f,    k) {
    for(k in volatile) clobbers[f,volatile[k]]=1
}
function record_callee_clobbers(f,    k,t,op,n,a,d,key) {
    clobbers[f,"rax"]=1
    for(k=1;k<=flast[f];k++) {
        t=fcode[f,k]; op=t; sub(/ .*/,"",op)
        sub(/^[^ ]+ */, "",t); n=split(t,a,/, /); d=a[n]
        if(op=="ret" || op=="pushq" || op ~ /^(cmp|test)q$/) continue
        if(op ~ /^j/) {
            if(op=="jmp" && !(d SUBSEP f in flabel_in)) {
                if(d ~ /^tl_abort_thunk\./ || d==".L_tl_abort_tl_shift_abort_at") continue
                if(index(d,prefix)==1) {
                    key=substr(d,length(prefix)+1)
                    if(key in has_body) cedge[f,key]=1
                    else mark_all_volatile(f)
                } else mark_all_volatile(f)
            }
            continue
        }
        if(op=="call") {
            if(d ~ /^tl_abort_thunk\./ || d==".L_tl_abort_tl_shift_abort_at") continue
            if(index(d,prefix)==1) {
                key=substr(d,length(prefix)+1)
                if(key in has_body) cedge[f,key]=1
                else mark_all_volatile(f)
            } else mark_all_volatile(f)
            continue
        }
        if(op=="popq" || op=="leaq" || op ~ /^mov(q|l|b|zbl)$/ || op ~ /^(addq|subq|and[ql]|orq|xor[ql]|sh[lr]q|imulq|negq|notq)$/) {
            if(parkxmm(d)) clobbers[f,substr(d,2)]=1
            else if(d ~ /^%/ && d!="%rsp") clobbers[f,reg(d)]=1
        } else {
            mark_all_volatile(f)
        }
    }
}
function compute_clobbers(    i,f,e,parts,r,changed) {
    for(i=1;i<=nfun;i++) record_callee_clobbers(fun_order[i])
    changed=1
    while(changed) {
        changed=0
        for(e in cedge) {
            split(e,parts,SUBSEP)
            for(i in volatile) {
                r=volatile[i]
                if(clobbers[parts[2],r] && !clobbers[parts[1],r]) {
                    clobbers[parts[1],r]=1; changed=1
                }
            }
        }
    }
}
function analyze(    i,k,op,ops,n,a,d,v,ret,t,ckey) {
    if(!last || (last==1 && code[1]=="ret")) fail("empty body")
    if(seen[fun]++) fail("duplicate symbol")
    delete marked; delete saved; delete depth; delete queued; delete queue; delete state
    for(i in regs) state[regs[i]]=1
    for(i=1;i<=length(sig[fun]);i++) state[abi[i]]=(substr(sig[fun],i,1)=="S")
    state["flags"]=1; sp=tail=0
    # Stack slots can retain earlier calls’ secrets. Pre-taint the finite
    # frame interval before propagating stores and joins.
    frameAlias=0; frame=128
    for(k=1;k<=last;k++) {
        # Outside a fixed displacement load/store or a static adjustment,
        # using rsp can form an alias. It may escape via registers or memory.
        t=code[k]; op=t; sub(/ .*/, "",op)
        sub(/^[^ ]+ */, "",t); n=split(t,a,/, /)
        for(i=1;i<=n;i++) {
            if(a[i] !~ /%(r|e)sp/) continue
            if(directstack(a[i])) {
                if(op=="leaq") frameAlias=1
            } else if(a[i] ~ /\(/) fail("unsupported stack address")
            else if(code[k] !~ /^(subq|addq) \$(0|[1-9][0-9]*), %rsp$/) frameAlias=1
        }
        if(code[k] ~ /^subq \$[0-9]+, %rsp$/) frame+=int(substr(code[k],7))
        if(code[k] ~ /^pushq /) frame+=8
    }
    addressTaken[fun]=frameAlias
    if(frame%8) fail("unaligned frame")
    invalidate(-frame,32)
    edge(1)
    for(i=1;i<=tail;i++) {
        pc=queue[i]; queued[pc]=0; sp=depth[pc]; delete state
        n=split(saved[pc],a," "); for(k=1;k<=n;k++) state[a[k]]=1
        t=code[pc]; op=t; sub(/ .*/,"",op)
        sub(/^[^ ]+ */, "",t); n=split(t,a,/, /); d=a[n]
        if(op=="ret") {
            if(sp!=0) fail("unbalanced frame at return")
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
            # The analyzed internal callees store below their entry rsp.
            # An escaped frame address also permits writes to caller locals.
            invalidate(-frame,frameAlias ? 32 : sp-8)
            if(index(d,prefix)==1 && (substr(d,length(prefix)+1) in has_body)) {
                ckey=substr(d,length(prefix)+1)
                for(k in volatile) if(clobbers[ckey,volatile[k]]) state[volatile[k]]=1
            } else {
                for(k in volatile) state[volatile[k]]=1
            }
            state["rax"]=ret; state["flags"]=1
        } else if(op=="pushq") {
            v=value(d); sp-=8; state["stack" sp]=v
        } else if(op=="popq") {
            if(d !~ /^%/) fail("unsupported pop destination")
            writeval(d,state["stack" sp]+0,op); sp+=8
        } else if(op=="leaq") writeval(d,addr(a[1]),op)
        else if(op=="movq" && n==2 && (parkxmm(a[1]) || parkxmm(d))) {
            if(gpr64(a[1]) && a[1]!="%rsp" && parkxmm(d)) state[substr(d,2)]=state[reg(a[1])]+0
            else if(parkxmm(a[1]) && gpr64(d)) writeval(d,state[substr(a[1],2)]+0,op)
            else fail("unsupported xmm move")
        }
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
        if(sp < -frame || sp > 0 || sp%8) fail("stack pointer outside modeled frame")
        recorddepth(-sp)
        edge(pc+1)
    }
}
function finish(    k,lbl) {
    if(fun!="") {
        if(fun in has_body) fail("duplicate symbol")
        has_body[fun]=1
        fun_order[++nfun]=fun
        flast[fun]=last
        for(k=1;k<=last;k++) fcode[fun,k]=code[k]
        for(lbl in label) { flabel[fun,lbl]=label[lbl]; flabel_in[lbl,fun]=1 }
    }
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
        compute_clobbers()
        for(fi=1;fi<=nfun;fi++) {
            fun=fun_order[fi]; last=flast[fun]
            delete code; delete label
            for(k=1;k<=last;k++) code[k]=fcode[fun,k]
            for(lp in flabel) {
                split(lp,parts,SUBSEP)
                if(parts[1]==fun) label[parts[2]]=flabel[lp]
            }
            analyze()
        }
        for(name in sig) if(!(name in seen)) fail("missing " name)
        # Existing tree! gate verifies at least these depths below the call.
        for(name in sig) {
            depthbytes=calltree(name)
            if(depthbytes>(target ~ /windows/ ? 5360 : 5144)) fail("kernel exceeds tree scrub window")
            if(report) print name, depthbytes
        }
    }
}
' "$1"
}

# Feed small synthetic bodies through the same analysis. Require the precise
# diagnostic so an incomplete fixture cannot pass via the missing-symbol check.
case "$target" in *windows*) arg=%rcx; mask=%rdx ;; *) arg=%rdi; mask=%rsi ;; esac
for effect in "movq $mask, (%rax)" "call _tl_crypto_curve25519_field_zero_bang"; do
    if diagnostic=$(audit - 2>&1 <<EOF
_tl_crypto_curve25519_field_select_bang:
    subq \$136, %rsp
    movq \$0, 40(%rsp)
    leaq 40(%rsp), %rax
    movq %rax, $arg
    $effect
    cmpq \$0, 40(%rsp)
    jne .Ldone
.Ldone:
    addq \$136, %rsp
    ret
EOF
    ); then exit 1; fi
    case "$diagnostic" in *"secret-dependent branch"*) ;; *) echo "$diagnostic" >&2; exit 1 ;; esac
done
# Taint must propagate through the emergency-park XMM registers and re-taint on calls.
for setup in "movq $mask, %xmm4" "movq $arg, %xmm4
    call _tl_crypto_curve25519_field_zero_bang"; do
    if diagnostic=$(audit - 2>&1 <<EOF
_tl_crypto_curve25519_field_select_bang:
    subq \$136, %rsp
    $setup
    movq %xmm4, %rax
    cmpq \$0, %rax
    jne .Ldone
.Ldone:
    addq \$136, %rsp
    ret
EOF
    ); then exit 1; fi
    case "$diagnostic" in *"secret-dependent branch"*) ;; *) echo "$diagnostic" >&2; exit 1 ;; esac
done
# Unsupported forms must fail on their operand even when they carry public data.
for instruction in \
    'movq $0, 0x28(%rsp)' \
    'popq 8(%rsp)' \
    'movq %rax, %xmm0' \
    'addq %xmm4, %rax' \
    'movq (%rsp), %xmm4' \
    'movq %xmm4, %rsp'; do
    case "$instruction" in
        popq*) expected='unsupported pop destination' ;;
        *'(%rsp), %xmm4') expected='unsupported xmm move' ;;
        *' %rsp') expected='unsupported stack pointer write' ;;
        *'%xmm0') expected='unknown register xmm0' ;;
        addq*) expected='unknown register xmm4' ;;
        *) expected='unsupported stack address' ;;
    esac
    if diagnostic=$(audit - 2>&1 <<EOF
_tl_crypto_curve25519_field_select_bang:
    subq \$136, %rsp
    $instruction
    addq \$136, %rsp
    ret
EOF
    ); then exit 1; fi
    case "$diagnostic" in *"$expected"*) ;; *) echo "$diagnostic" >&2; exit 1 ;; esac
done
audit "$assembly"
