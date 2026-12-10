;; compiler_x64_mir_ipra_tests.tl - Unit tests for structured live-record IPRA.
(import compiler_x64_mir_ipra as x64_ipra)
(import compiler_backend_state as be_state)
(import compiler_backend_scalar as be_scalar)
(import compiler_backend_peephole as be_peephole)
(import compiler_intern as ci)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as backend_string_i64_map)
(import stdlib.string)
(import stdlib.text_buf)
(import stdlib.test)

(define (mir-ipra-test-fold-single-fn-fails? [body-asm : String]) : bool
  (let
    [state : be_state.CompilerBackendState
      (be_state.compiler-backend-state-new
        (ci.intern-compat-state-capture-active))]
    [_tm : unit
      (be_state.compiler-backend-state-set-tail-merging-enabled! state true)]
    [stream : be_state.CompilerBackendStreamState
      (be_state.compiler-backend-state-stream-state state)]
    [tb : text_buf.TextBuf
      (text_buf.append
        (text_buf.append
          (text_buf.append (text_buf.empty) "    .globl _tl_fn\n_tl_fn:\n")
          body-asm)
        "    ret\n")]
    [chunks : be_state.CompilerBackendPeepholeChunkArray
      (be_peephole.compiler-backend-peephole-chunk-array tb)]
    [records : be_state.CompilerBackendPeepholeLineVec
      (be_peephole.compiler-backend-peephole-asm-once-records-chunks
        state
        stream
        chunks
        true)]
    [sym-map : backend_string_i64_map.Map
      (backend_string_i64_map.with-capacity 2)]
    [_ins : unit (backend_string_i64_map.insert-ref! (&mut sym-map) "_tl_fn" 0)]
    [sym-cell : (__tl_dyn-array backend_string_i64_map.Map)
      (__tl_make-array sym-map)]
    [scc-id : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [scc-needs : (__tl_dyn-array bool) (__tl_make-array bool 1)]
    [scc-gp : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [scc-xmm : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [scc-fail : (__tl_dyn-array bool) (__tl_make-array bool 1)]
    [fn-seen : (__tl_dyn-array bool) (__tl_make-array bool 1)]
    [has-tail : (__tl_dyn-array bool) (__tl_make-array bool 1)]
    [emitted-known : (__tl_dyn-array bool) (__tl_make-array bool 1)]
    [emitted-gp : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [emitted-xmm : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    (set! (array-ref scc-id 0) 0)
    (set! (array-ref scc-needs 0) true)
    (let
      [ctx : i64
        (x64_ipra.mir-ipra-stream-fold-ctx-new
          (unsafe
            (__tl_array-data scc-needs))
          (unsafe
            (__tl_array-data scc-gp))
          (unsafe
            (__tl_array-data scc-xmm))
          (unsafe
            (__tl_array-data scc-fail))
          (unsafe
            (__tl_array-data fn-seen))
          (unsafe
            (__tl_array-data has-tail))
          (unsafe
            (__tl_array-data sym-cell))
          (unsafe
            (__tl_array-data scc-id))
          (unsafe
            (__tl_array-data emitted-known))
          (unsafe
            (__tl_array-data emitted-gp))
          (unsafe
            (__tl_array-data emitted-xmm)))]
      (x64_ipra.mir-ipra-stream-fold-ctx-set-batch! ctx 0 1)
      (x64_ipra.mir-ipra-fold-live-records! ctx (& records) state)
      (and
        (> records.len 2)
        (!=
          (unsafe
            (deref (ptr-offset (__tl_array-data records.lines) 2)).tokens)
          0)
        (array-ref fn-seen 0)
        (array-ref scc-fail 0)))))

(test
  mir-ipra-register-and-mnemonic-edge-cases
  (let
    [state : be_state.CompilerBackendState
      (be_state.compiler-backend-state-new
        (ci.intern-compat-state-capture-active))]
    [hi-byte : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone
        "    movb $1, %ah\n    movb $2, %ch\n    movb $3, %dh\n    movb $4, %bh\n    ret\n"
        false
        state)]
    [avx512-hi : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone
        "    vmovdqa64 (%rdi), %zmm17{k1}{z}\n    kmovw %eax, %k3\n    vaddpd %zmm1, %zmm2, %zmm15{k1}\n    movq %rax, %fs:0\n    ret\n"
        false
        state)]
    [rep-ops : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone
        "    rep movsb\n    rep ret\n"
        false
        state)]
    [rep-stos : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone
        "    rep stosq\n    ret\n"
        false
        state)]
    [lock-xadd : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone
        "    lock xaddq %r9, (%rdi)\n    lock cmpxchgq %r10, (%rsi)\n    ret\n"
        false
        state)]
    [xchg-two : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone
        "    xchgq %r8, %r11\n    ret\n"
        false
        state)]
    [cmpxchg16 : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone
        "    lock cmpxchg16b (%rdi)\n    ret\n"
        false
        state)]
    [sign-ext : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone
        "    cltq\n    cqto\n    ret\n"
        false
        state)]
    [fail-ops-1 : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone "    cpuid\n" false state)]
    [fail-ops-2 : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone "    xgetbv\n" false state)]
    [fail-ops-3 : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone "    vzeroall\n" false state)]
    [fail-ops-4 : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone
        "    vpgatherdd %ymm2, (%rdi,%ymm1,4), %ymm0\n"
        false
        state)]
    (test.assert-true
      (and (not hi-byte.fail-closed?) (= hi-byte.gp 15) (= hi-byte.xmm 0))
      "%ah/%ch/%dh/%bh map to GP bits 0..3")
    (test.assert-true
      (and
        (not avx512-hi.fail-closed?)
        (= avx512-hi.gp 0)
        (= avx512-hi.xmm 32768))
      "zmm17/k3/%fs:0 ignored while zmm15{k1} records bit 15")
    (test.assert-true
      (and (not rep-ops.fail-closed?) (= rep-ops.gp 194))
      "rep movsb clobbers 194 and rep ret clobbers 0")
    (test.assert-true
      (and (not rep-stos.fail-closed?) (= rep-stos.gp 130))
      "rep stosq clobbers 130")
    (test.assert-true
      (and (not lock-xadd.fail-closed?) (= lock-xadd.gp 513))
      "lock xaddq %r9,(%rdi) + lock cmpxchgq %r10,(%rsi) clobber %r9 and %rax")
    (test.assert-true
      (and (not xchg-two.fail-closed?) (= xchg-two.gp 2304))
      "xchgq writes both operand registers")
    (test.assert-true
      (and (not cmpxchg16.fail-closed?) (= cmpxchg16.gp 5))
      "cmpxchg16b clobbers %rax and %rdx")
    (test.assert-true
      (and (not sign-ext.fail-closed?) (= sign-ext.gp 5))
      "cltq + cqto clobber %rax and %rdx")
    (test.assert-true
      (and
        fail-ops-1.fail-closed?
        fail-ops-2.fail-closed?
        fail-ops-3.fail-closed?
        fail-ops-4.fail-closed?)
      "cpuid, xgetbv, vzeroall, and vpgather* fail closed")))

(test
  mir-ipra-copy-thunk-prerecorded-xmm-mask
  (let
    [state : be_state.CompilerBackendState
      (be_state.compiler-backend-state-new
        (ci.intern-compat-state-capture-active))]
    [sym0 : String
      (be_scalar.compiler-backend-copy-thunk-register
        "64|%rax|%rdx|0|%xmm2"
        "    movups (%rax), %xmm2\n    movups %xmm2, (%rdx)\n"
        state)]
    [sym1 : String
      (be_scalar.compiler-backend-copy-thunk-register
        "48|%r10|%r11|8|%xmm11"
        "    movups (%r10), %xmm11\n    movups %xmm11, 8(%r11)\n"
        state)]
    [sym2 : String
      (be_scalar.compiler-backend-copy-thunk-register
        "24|%rax|%rdx|0|%xmm2-5"
        "    movups (%rax), %xmm2\n"
        state)]
    [sym3 : String
      (be_scalar.compiler-backend-copy-thunk-register
        "32|%rax|%rdx|0|%xmm2-5"
        "    movups (%rax), %xmm2\n"
        state)]
    [sym4 : String
      (be_scalar.compiler-backend-copy-thunk-register
        "48|%rax|%rdx|0|%xmm2-5"
        "    movups (%rax), %xmm2\n"
        state)]
    [sym5 : String
      (be_scalar.compiler-backend-copy-thunk-register
        "64|%rax|%rdx|0|%xmm2-5"
        "    movups (%rax), %xmm2\n"
        state)]
    [sym6 : String
      (be_scalar.compiler-backend-copy-thunk-register
        "bad|%rax|%rdx|0|%xmm2-5"
        "    movups (%rax), %xmm2\n"
        state)]
    [acc-ok : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone
        "    call tl_copy_chunks_0\n    call tl_copy_chunks_1\n    ret\n"
        false
        state)]
    [acc-rot-24 : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone
        "    call tl_copy_chunks_2\n    ret\n"
        false
        state)]
    [acc-rot-32 : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone
        "    call tl_copy_chunks_3\n    ret\n"
        false
        state)]
    [acc-rot-48 : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone
        "    call tl_copy_chunks_4\n    ret\n"
        false
        state)]
    [acc-rot-64 : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone
        "    call tl_copy_chunks_5\n    ret\n"
        false
        state)]
    [acc-rot-bad : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone
        "    call tl_copy_chunks_6\n    ret\n"
        false
        state)]
    [acc-oob : x64_ipra.MirIpraClobberAcc
      (x64_ipra.mir-ipra-scan-text-standalone
        "    call tl_copy_chunks_99\n    ret\n"
        false
        state)]
    (test.assert-true
      (and
        (string.eq (& sym0) "tl_copy_chunks_0")
        (string.eq (& sym1) "tl_copy_chunks_1")
        (string.eq (& sym2) "tl_copy_chunks_2")
        (string.eq (& sym3) "tl_copy_chunks_3")
        (string.eq (& sym4) "tl_copy_chunks_4")
        (string.eq (& sym5) "tl_copy_chunks_5")
        (string.eq (& sym6) "tl_copy_chunks_6"))
      "copy-thunk registration names match sequential ids")
    (test.assert-true
      (and
        (not acc-ok.fail-closed?)
        (= acc-ok.gp 0)
        (= acc-ok.xmm (bit-or (shl 1 2) (shl 1 11))))
      "copy-thunk calls resolve exact pre-recorded XMM bitmasks with 0 GP clobbers")
    (test.assert-true
      (and
        (not acc-rot-24.fail-closed?)
        (= acc-rot-24.gp 0)
        (= acc-rot-24.xmm 4)
        (not acc-rot-32.fail-closed?)
        (= acc-rot-32.gp 0)
        (= acc-rot-32.xmm 12)
        (not acc-rot-48.fail-closed?)
        (= acc-rot-48.gp 0)
        (= acc-rot-48.xmm 28)
        (not acc-rot-64.fail-closed?)
        (= acc-rot-64.gp 0)
        (= acc-rot-64.xmm 60)
        acc-rot-bad.fail-closed?)
      "rotating %xmm2-5 copy-thunk keys resolve exact XMM bitmasks by byte count and fail closed on malformed size")
    (test.assert-true
      acc-oob.fail-closed?
      "unknown copy-thunk index fails closed")))

(test
  mir-ipra-fold-live-records-waves
  (let
    [state : be_state.CompilerBackendState
      (be_state.compiler-backend-state-new
        (ci.intern-compat-state-capture-active))]
    [_tm : unit
      (be_state.compiler-backend-state-set-tail-merging-enabled! state true)]
    [stream : be_state.CompilerBackendStreamState
      (be_state.compiler-backend-state-stream-state state)]
    [asm : String
      "    .globl _tl_leaf_a\n_tl_leaf_a:\n    .cfi_startproc\n    # comment; ignored\n    movl $7, %eax\n    movq %r9, -8(%rsp)\n    xorps %xmm3, %xmm3\n    ret\n    .cfi_endproc\n    .globl _tl_caller_b\n_tl_caller_b:\n    pushq %rbx\n    call _tl_leaf_a\n    addq %rdi, %r10\n    popq %rbx\n    ret\n"]
    [chunks : be_state.CompilerBackendPeepholeChunkArray
      (be_peephole.compiler-backend-peephole-chunk-array
        (text_buf.append (text_buf.empty) asm))]
    [records : be_state.CompilerBackendPeepholeLineVec
      (be_peephole.compiler-backend-peephole-asm-once-records-chunks
        state
        stream
        chunks
        true)]
    [sym-map : backend_string_i64_map.Map
      (backend_string_i64_map.with-capacity 4)]
    [_ins0 : unit
      (backend_string_i64_map.insert-ref! (&mut sym-map) "_tl_leaf_a" 0)]
    [_ins1 : unit
      (backend_string_i64_map.insert-ref! (&mut sym-map) "_tl_caller_b" 1)]
    [sym-cell : (__tl_dyn-array backend_string_i64_map.Map)
      (__tl_make-array sym-map)]
    [scc-id : (__tl_dyn-array i64) (__tl_make-array i64 2)]
    [scc-needs : (__tl_dyn-array bool) (__tl_make-array bool 2)]
    [scc-gp : (__tl_dyn-array i64) (__tl_make-array i64 2)]
    [scc-xmm : (__tl_dyn-array i64) (__tl_make-array i64 2)]
    [scc-fail : (__tl_dyn-array bool) (__tl_make-array bool 2)]
    [fn-seen : (__tl_dyn-array bool) (__tl_make-array bool 2)]
    [has-tail : (__tl_dyn-array bool) (__tl_make-array bool 2)]
    [emitted-known : (__tl_dyn-array bool) (__tl_make-array bool 2)]
    [emitted-gp : (__tl_dyn-array i64) (__tl_make-array i64 2)]
    [emitted-xmm : (__tl_dyn-array i64) (__tl_make-array i64 2)]
    (set! (array-ref scc-id 0) 0)
    (set! (array-ref scc-id 1) 1)
    (set! (array-ref scc-needs 0) true)
    (set! (array-ref scc-needs 1) true)
    (let
      [ctx : i64
        (x64_ipra.mir-ipra-stream-fold-ctx-new
          (unsafe
            (__tl_array-data scc-needs))
          (unsafe
            (__tl_array-data scc-gp))
          (unsafe
            (__tl_array-data scc-xmm))
          (unsafe
            (__tl_array-data scc-fail))
          (unsafe
            (__tl_array-data fn-seen))
          (unsafe
            (__tl_array-data has-tail))
          (unsafe
            (__tl_array-data sym-cell))
          (unsafe
            (__tl_array-data scc-id))
          (unsafe
            (__tl_array-data emitted-known))
          (unsafe
            (__tl_array-data emitted-gp))
          (unsafe
            (__tl_array-data emitted-xmm)))]
      ;; Wave 0: fold `_tl_leaf_a` from live peephole records.
      (x64_ipra.mir-ipra-stream-fold-ctx-set-batch! ctx 0 1)
      (x64_ipra.mir-ipra-fold-live-records! ctx (& records) state)
      (test.assert-true
        (and
          (array-ref fn-seen 0)
          (not (array-ref fn-seen 1))
          (not (array-ref scc-fail 0))
          (= (array-ref scc-gp 0) 1)
          (= (array-ref scc-xmm 0) 8))
        "live-record fold extracts exact _tl_leaf_a masks and skips out-of-batch functions")
      ;; Publish `_tl_leaf_a` emitted clobbers, then fold wave 1 (`_tl_caller_b`).
      (set! (array-ref emitted-known 0) true)
      (set! (array-ref emitted-gp 0) (array-ref scc-gp 0))
      (set! (array-ref emitted-xmm 0) (array-ref scc-xmm 0))
      (x64_ipra.mir-ipra-stream-fold-ctx-set-batch! ctx 1 2)
      (x64_ipra.mir-ipra-fold-live-records! ctx (& records) state)
      (test.assert-true
        (and
          (array-ref fn-seen 1)
          (not (array-ref scc-fail 1))
          (= (array-ref scc-gp 1) (bit-or 1 (bit-or (shl 1 3) (shl 1 10))))
          (= (array-ref scc-xmm 1) 8))
        "live-record fold unions callee clobbers + caller writes across waves"))))

(test
  mir-ipra-fold-live-records-soundness-fail-closed
  (test.assert-true
    (mir-ipra-test-fold-single-fn-fails?
      "    je .Lok; movq $1, %r8\n    movq %rdi, %rax\n.Lok:\n")
    "streaming fold fails closed on multi-statement branch line")
  (test.assert-true
    (mir-ipra-test-fold-single-fn-fails? "    pushq %rbx; movq $1, %r8\n")
    "streaming fold fails closed on multi-statement push line")
  (test.assert-true
    (mir-ipra-test-fold-single-fn-fails? "    movq $1, %rax; movq $2, %r8\n")
    "streaming fold fails closed on multi-statement mov line")
  (test.assert-true
    (mir-ipra-test-fold-single-fn-fails? "foo: movq $1, %r8; bar:\n")
    "streaming fold fails closed on multi-statement label line")
  (test.assert-true
    (mir-ipra-test-fold-single-fn-fails?
      "    jfoo .Lok\n    movq %rdi, %rax\n.Lok:\n")
    "streaming fold fails closed on unknown j* mnemonic"))