(import compiler_ast_types as ast)
(import compiler_backend as backend)
(import compiler_backend_peephole as peephole)
(import compiler_backend_state as state)
(import compiler_backend_tests as fixtures)
(import compiler_builtin_ids as builtins)
(import compiler_intern as intern)
(import compiler_ir_text as irt)
(import compiler_ir_types as ir)
(import compiler_profile_state as profile)
(import compiler_x64_mir_object as mir)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)
(import stdlib.text_buf)

;; The direct leaf goes to the object. EntryArgc falls back to text and
;; materializes a stack home. Forwarding its return leaves the store dead.
(test
  backend-frame-stores-mixed-mir-sink
  (builtins.compiler-builtin-initialize-for-parse!)
  (let
    [bs
      (state.compiler-backend-state-new
        (intern.intern-compat-state-capture-active))]
    [functions (ir.compiler-ir-function-builder-with-capacity 3)]
    (ir.compiler-ir-function-builder-push!
      (&mut functions)
      (irt.func "function @direct() -> i64 vars 0 {
entry:
  return 7
}"))
    (ir.compiler-ir-function-builder-push!
      (&mut functions)
      (irt.func
        "function @count() -> i64 vars 1 {
entry:
  %0 = entry_argc
  return %0
}"))
    ;; Entry validation requires the parser's builtin ID for main.
    (ir.compiler-ir-function-builder-push!
      (&mut functions)
      (Function
        builtins.compiler-builtin-id-fix-main
        (ir.compiler-ir-param-seq-empty)
        (I64)
        2
        (ir.compiler-ir-blocks
          (ir.CompilerIrBlock.Block
            (ir.compiler-ir-label "entry")
            (irt.instrs
              "%0 = call direct() : i64
  %1 = call count() : i64
  return %1")))
        Ordinary
        false))
    (state.compiler-backend-state-set-opt-level! bs 1)
    (match (backend.compiler-backend-emit-program-mir-object-with-pools-and-crt-and-profile-state-backend-state
      bs
      (ast.ast-node-pool-reader-context-current)
      (Program
        (ir.compiler-ir-global-seq-empty)
        (ir.compiler-ir-function-builder-to-seq functions)
        (ir.compiler-ir-extern-seq-empty)
        (ir.CompilerIrReturnStorageAuthority.None))
      (state.CompilerBackendTarget.Linux)
      (state.CompilerBackendMode.Scalar)
      (ir.compiler-source-spans-empty)
      true
      false
      (profile.compiler-profile-state-new))
      [(Ok u)
        (test.assert-true
          (and
            (= (mir.mir-object-unit-function-count (& u)) 1)
            (not (string.contains (& u.legacy-asm) "_tl_direct:"))
            (string.contains (& u.legacy-asm) "_tl_start:")
            (string.contains (& u.legacy-asm) "    call main\n"))
          "the executable tail calls main alongside a direct MIR leaf")
        (test.assert-true
          (and
            (string.contains (& u.legacy-asm) "_tl_count:")
            (string.contains
              (& u.legacy-asm)
              "movq .L_tl_argc(%rip), %r11\n    movq %r11, %rax\n    ret\n    .size _tl_count")
            (not
              (string.contains
                (& u.legacy-asm)
                "movq .L_tl_argc(%rip), %r11\n    movq %r11, -8(%rsp)")))
          "the mixed sink resolves the fallback's dead stack home")]
      [(Err _) (test.assert-true false "mixed MIR emission failed")])))

;; Inspect the producer directly. No pass over returned records has run.
(test
  backend-frame-stores-resolved-before-rmw
  (builtins.compiler-builtin-initialize-for-parse!)
  (let
    [session (fixtures.compiler-backend-peephole-test-session-new)]
    [bs session.backend-state]
    [stream session.stream]
    [body
      (text_buf.append
        (text_buf.empty)
        ".globl first
first:
    ret
.globl untracked
untracked:
    movq $91, 8(%rsp)
.globl second
second:
    movq %rax, 16(%rsp)
    movq 16(%rsp), %rcx
    movq $93, 24(%rsp)
")]
    (backend.compiler-backend-sweep-record! bs stream "first" 8 32 0 8 0 false)
    (backend.compiler-backend-sweep-record! bs stream "second" 8 32 0 8 0 false)
    (backend.compiler-backend-sweep-record! bs stream "last" 8 32 0 8 0 false)
    ;; Force the live array to grow after saving both candidate indices.
    (for [i (iterator.range 0 128)]
      (set! body (text_buf.append body "#\n")))
    (set!
      body
      (text_buf.append
        body
        ".ifdef .L_tl_abort_table
    cmpq $0, 24(%rsp)
.endif
.globl last
last:
    movq $94, 32(%rsp)"))
    (let
      [records
        (peephole.compiler-backend-peephole-asm-once-records
          bs
          stream
          (text_buf.render body)
          false)]
      [bounds records.sweep-boundary-len]
      [output (peephole.compiler-backend-peephole-records-render-plain records)]
      (test.assert-i64-eq bounds 5 "IPRA keeps global and helper boundaries")
      (test.assert-i64-eq
        (profile.compiler-profile-metrics-value
          (state.compiler-backend-state-metrics bs)
          state.compiler-backend-sweep-swept-stores-metric)
        3
        "deaths are visible at the producer boundary, including the final record")
      (test.assert-true
        (and
          (string.contains (& output) "$91, 8(%rsp)")
          (string.contains (& output) "movq %rax, %rcx")
          (not (string.contains (& output) "16(%rsp)"))
          (not (string.contains (& output) "$93"))
          (not (string.contains (& output) "$94")))
        "only surviving reads in the matched function keep stores live"))
    (backend.compiler-backend-peephole-records-retire! stream)
    (backend.compiler-backend-sweep-reset! bs stream)))

(test
  backend-frame-stores-operand-depth-and-width
  (builtins.compiler-builtin-initialize-for-parse!)
  (let
    [session (fixtures.compiler-backend-peephole-test-session-new)]
    ;; Both references on this synthetic line precede the width witness.
    [body
      "operands:
    movq $1, 8(%rsp)
    movq $2, 32(%rsp)
    movq $3, 40(%rsp)
    movq $4, 56(%rsp)
    movq $5, 64(%rsp)
    movq $6, 72(%rsp)
    movq $7, 80(%rsp)
    movq $8, 112(%rsp)
    vtest 8(%rsp), 88(%rsp), %ymm0
    pushq 56(%rsp)
    popq 72(%rsp)
    ret
"]
    (backend.compiler-backend-sweep-record!
      session.backend-state
      session.stream
      "operands"
      8
      112
      0
      8
      0
      false)
    (let
      [output
        (fixtures.compiler-backend-peephole-test-session-asm session body)]
      (test.assert-true
        (and
          (string.contains (& output) "$1,")
          (string.contains (& output) "$2,")
          (not (string.contains (& output) "$3,"))
          (string.contains (& output) "$4,")
          (not (string.contains (& output) "$5,"))
          (string.contains (& output) "$6,")
          (not (string.contains (& output) "$7,"))
          (string.contains (& output) "$8,"))
        "push reads before the adjustment, pop after, and both wide spans protect their last word"))))

;; The first address precedes all stores and is inside three objects. The
;; second is at 48 only while the stack is lowered. In the next function
;; that same offset has no recorded object and protects the whole suffix.
(test
  backend-frame-stores-addresses-at-each-stack-depth
  (builtins.compiler-builtin-initialize-for-parse!)
  (let
    [session (fixtures.compiler-backend-peephole-test-session-new)]
    [bs session.backend-state]
    [stream session.stream]
    [body
      ".globl objects
objects:
    leaq 20(%rsp), %rcx
    movq $11, 8(%rsp)
    movq $12, 24(%rsp)
    movq $13, 32(%rsp)
    movq $14, 40(%rsp)
    movq $15, 56(%rsp)
    subq $16, %rsp
    leaq 64(%rsp), %rdx
    addq $16, %rsp
    ret
.globl unknown
unknown:
    leaq 48(%rsp), %rdx
    movq $21, 8(%rsp)
    movq $22, 40(%rsp)
    movq $23, 56(%rsp)
    ret
"]
    ;; RBP is at 64. The spans are [16,24), [8,24), [16,32) and [40,56).
    (backend.compiler-backend-sweep-addr-record! bs -48 8)
    (backend.compiler-backend-sweep-addr-record! bs -56 16)
    (backend.compiler-backend-sweep-addr-record! bs -48 16)
    (backend.compiler-backend-sweep-addr-record! bs -24 16)
    (backend.compiler-backend-sweep-record!
      bs
      stream
      "objects"
      8
      56
      0
      8
      0
      false)
    (backend.compiler-backend-sweep-record!
      bs
      stream
      "unknown"
      8
      56
      0
      8
      0
      false)
    (let
      [output
        (fixtures.compiler-backend-peephole-test-session-asm session body)]
      (test.assert-true
        (and
          (string.contains (& output) "$11,")
          (string.contains (& output) "$12,")
          (not (string.contains (& output) "$13,"))
          (string.contains (& output) "$14,")
          (not (string.contains (& output) "$15,")))
        "each address protects every containing object at its original depth")
      (test.assert-true
        (and
          (not (string.contains (& output) "$21,"))
          (not (string.contains (& output) "$22,"))
          (string.contains (& output) "$23,"))
        "neither addresses nor extents leak across a function boundary"))))

;; A Win64 frame beyond the bitmap limit uses exact read intervals. The
;; unaligned loads touch just one byte of each last protected slot.
(test
  backend-frame-stores-win64-wide-reads
  (builtins.compiler-builtin-initialize-for-parse!)
  (let
    [output
      (fixtures.compiler-backend-peephole-test-win64-asm
        "wide"
        320032
        40000
        0
        0
        0
        "wide:
    pushq %rbp
    movq %rsp, %rbp
    subq $320032, %rsp
    movq $11, 104(%rsp)
    movq $12, 112(%rsp)
    movq $13, 144(%rsp)
    movq $14, 152(%rsp)
    movq $15, 168(%rsp)
    vmovdqu64 41(%rsp), %zmm0
    movdqu 129(%rsp), %xmm1
    leaq 160(%rsp), %rax
    leave
    ret
")]
    (test.assert-true
      (and
        (string.contains (& output) "$11,")
        (not (string.contains (& output) "$12,"))
        (string.contains (& output) "$13,")
        (not (string.contains (& output) "$14,"))
        (string.contains (& output) "$15,"))
      "the Win64 fallback keeps overlapping slots and the address suffix")))

(test
  backend-frame-stores-cursor-survives-batch-rewind
  (builtins.compiler-builtin-initialize-for-parse!)
  (let
    [session (fixtures.compiler-backend-assembly-stream-test-session-new)]
    [bs session.backend-state]
    [stream session.stream]
    (backend.compiler-backend-sweep-record! bs stream "invalid" 8 32 0 8 0 true)
    (backend.compiler-backend-sweep-record! bs stream "empty" 8 32 0 8 0 false)
    (fixtures.compiler-backend-assembly-stream-test-session-process!
      session
      ".globl invalid
invalid:
    movq $11, 24(%rsp)
    leaq 8(%rsp), %rcx
    leaq 0(%rsp), %rsp
    movq %rax, %rcx
    ret
.globl empty
empty:
    leaq 8(%rsp), %rcx
    ret
")
    (backend.compiler-backend-assembly-stream-flush-batch! bs stream)
    (test.assert-i64-eq
      (unsafe
        (deref (state.compiler-backend-stream-state-view stream)).assembly-sweep-cursor)
      2
      "a rejected function and a candidate-free function each consume one entry")
    (backend.compiler-backend-sweep-record! bs stream "next" 8 32 0 8 0 false)
    (fixtures.compiler-backend-assembly-stream-test-session-process!
      session
      ".globl next
next:
    movq $12, 24(%rsp)
    ret
")
    (let
      [out
        (fixtures.compiler-backend-assembly-stream-test-session-finish-copy
          session)]
      (test.assert-true
        (and
          (string.contains (& out) "$11,")
          (not (string.contains (& out) "$12,")))
        "an inert move invalidates only its Win64 tail"))
    (fixtures.compiler-backend-assembly-stream-test-session-destroy! session)))