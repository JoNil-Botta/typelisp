#!/bin/sh
# Bound the retired Ed25519 signer call trees against the tree! scrub windows
# that reclaim them, with the depth walk of tests/public-tools/x25519-flow.sh.
# A tree is measured from the stack pointer at the calls that enter it, which
# is the stack pointer at the covering tree! call in the same frame. Pushes,
# return addresses and red-zone locals count; a tail jump is charged a full
# caller frame. Unknown callees, indirect edges and recursion fail.
#
# Each listed owner calls the scrubber once. A tail owner reaches its only
# `ret` straight from that call, so every callee retires before the scrub;
# an enclosing walk charges only the owner's frame. The secret field adapter
# scrubs after its callback, which is bounded separately; an enclosing walk
# charges the adapter's frame and its direct callees.
set -eu
asm=$1 target=$2
case $target in
    # Existing tree! gate verifies at least these depths below the call.
    linux-x86_64) floor=5144 ;;
    windows-x86_64) floor=5360 ;;
    *) exit 2 ;;
esac
awk -v floor="$floor" -v report="${ED25519_FLOW_REPORT:-}" '
function fail(m) { print m > "/dev/stderr"; failed=1; exit 1 }
function depth(n,   i,c,subdepth,best) {
    if (n==scrub) fail("unlisted scrub caller")
    if (!(n in body)) fail("missing callee " n)
    if (n in cache) return cache[n]
    if (n in tail) return cache[n]=frame[n]+red[n]
    if (visiting[n]) fail("recursive edge at " n)
    if (n in indirect && !(n in adapter)) fail("indirect edge in " n ": " indirect[n])
    if (n in bad) fail("unknown frame adjustment in " n ": " bad[n])
    visiting[n]=1
    best=red[n]
    for (i=1;i<=edges[n];i++) {
        c=child[n,i]
        if (n in adapter && c==scrub) continue
        # Verification hashes only R, A and M, and runs its equation under
        # the public adapter, which wipes its work array and scrubs its
        # callbacks. Its own frame, holding the candidate S, is charged.
        if (n==m "verify" && (c ~ /_crypto_sha512_/ || c==f "with_public_field_wide_bang")) continue
        subdepth=8+depth(c); if(subdepth>best) best=subdepth
    }
    visiting[n]=0
    return cache[n]=frame[n]+best
}
# The deepest tree a tail owner enters before its scrub.
function owned(n,   i,subdepth,best,scrubs) {
    if (!(n in body)) fail("missing scrub owner " n)
    if (rets[n]!=1 || !tailed[n] || exits[n]) fail("scrub is not the only exit of " n)
    best=0
    for (i=1;i<=edges[n];i++) {
        if (child[n,i]==scrub) { scrubs++; continue }
        subdepth=8+depth(child[n,i]); if(subdepth>best) best=subdepth
    }
    if (scrubs!=1) fail("expected one scrub call in " n)
    return best
}
function bound(label, d) {
    if (d>floor) fail("uncovered " label " depth " d " exceeds " floor)
    if (report) print "# " label " depth " d
}
BEGIN {
    m="_tl_crypto_ed25519_stdlib_crypto_ed25519_"
    f="_tl_stdlib_crypto_curve25519_field_stdlib_crypto_curve25519_field_"
    scrub="_tl_stdlib_crypto_stack_scrub_stdlib_crypto_stack_scrub_tree_bang"
    callback=".L_tl_fn_entry___tl_lambda_crypto_ed25519_u2etl_colon_colonstdlib_u2ecrypto_ed25519_slashfixed_base_bang_0"
    split("sign signer_from_seed signer_from_openssh expand_seed hash_scalar_bang", names, " ")
    for (i in names) tail[m names[i]]
    adapter[f "with_secret_field_wide_bang"]
    # Frameless runtime copy leaves: only their return address is charged.
    body["tl_memcpy"]=1; body["tl_mem_copy_fwd"]=1; body["tl_mem_copy8_fwd"]=1
    # Runtime allocation for secret owners handles only sizes and pointers.
    body["tl_alloc"]=1; body["tl_alloc16"]=1; body["tl_alloc32"]=1; body["tl_alloc_zeroed"]=1
}
/^[[:space:]]*\.(section|size|pushsection|seh_endproc)( |$)|^\.L_tl_seh_end_/ {name=""}
/^([_.][^ ]*|tl_copy_chunks_[0-9]+):$/ {
    n=$0; sub(/:$/,"",n)
    if (n ~ /^(_tl_|\.L_tl_fn_entry_|tl_copy_chunks_[0-9]+$)/) { name=n; body[n]=0; scrubbed=0; next }
    # A jump target between the scrub and the return could bypass the scrub.
    if (name && scrubbed) scrubbed=0
}
!name || /^    \./ {next}
/^    ret$/ { rets[name]++; if (scrubbed) tailed[name]=1 }
# Only the frameless result copy may follow the scrub.
/^    (call|jmp|j[a-z]+) / && scrubbed && !/^    call tl_copy_chunks_[0-9]+$/ {scrubbed=0}
/^    (call|jmp) / {
    # Fatal aborts do not return into retired frames.
    if ($2 ~ /^(tl_abort_thunk\.|\.L_tl_abort|tl_[a-z0-9]+_abort$|tl_abort_string$)/) next
    # A local switch dispatch is not an edge; any other pointer target is.
    if ($0 ~ /^    jmp \*%r[a-z0-9]+$/ && NR-switched<=4) next
    if ($2 ~ /^\*/) { indirect[name]=$0; next }
    if ($1=="jmp" && $2 ~ /^(_tl_|\.L_tl_fn_entry_)/) exits[name]++
    if ($1=="call" || $2 ~ /^(_tl_|\.L_tl_fn_entry_|tl_copy_chunks_)/) child[name,++edges[name]]=$2
    if ($2==scrub) scrubbed=1
}
/^    pushq / {frame[name]+=8}
/^    subq \$[0-9]+, %rsp$/ {frame[name]+=substr($2,2,length($2)-2)+0}
/^    [^#].*, %rsp$/ && !/^    (subq|addq) \$[0-9]+, %rsp$/ && !/^    movq %rbp, %rsp$/ {bad[name]=$0}
{
    if (match($0,/-[0-9]+\(%rsp\)/)) {
        offset=-int(substr($0,RSTART,RLENGTH))
        if(offset>red[name]) red[name]=offset
    }
    if ($0 ~ /^    [[:alpha:]]/) body[name]++
    if ($0 ~ /_switch_(table|base)\(/) switched=NR
}
END {
    if(failed) exit 1
    # The adapter calls the secret callback through its trampoline, then
    # scrubs from the same frame.
    bound("fixed-base callback", 8+depth(callback))
    # The verify public adapter holds a faulted candidate S (wiped as secret)
    # in its callback frame and scrubs it from the same frame.
    bound("equation callback", 8+depth(".L_tl_fn_entry_crypto_ed25519_u2etl_colon_colonstdlib_u2ecrypto_ed25519_slashequation_callback"))
    # The SHA-512 trees over the prefix and the seed, the reductions of r and
    # the fixed-base adapter retire inside their owners.
    bound("hash-scalar tree", owned(m "hash_scalar_bang"))
    bound("expand-seed tree", owned(m "expand_seed"))
    # The entry points scrub the signer frames and the scalar core.
    bound("sign tree", owned(m "sign"))
    bound("signer-from-seed tree", owned(m "signer_from_seed"))
    bound("signer-from-openssh tree", owned(m "signer_from_openssh"))
    if(failed) exit 1
}' "$asm"
