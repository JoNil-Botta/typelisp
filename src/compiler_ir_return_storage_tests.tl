;; Authored IR controls for signature/range admission. Expected decisions are
;; stated independently of the production proof; no rendered-output oracle.
(import compiler_ir_return_storage as storage)
(import compiler_ir_types as ir)
(import compiler_ir_text as irt)
(import compiler_ast_types as ast)
(import compiler_intern as ci)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import stdlib.test)

(test
  return-storage-type-list-bounds
  (let
    [pools (ast.ast-node-pool-context-new-with-capacities 4 16)]
    [scalar (ast.ast-node-pool-context-type-push pools (I64))]
    [bases (ast.ast-node-pool-context-type-segment-bases pools)]
    [count (ir.compiler-ir-type-pool-count pools)]
    [budget : i64 64]
    ;; A scalar node does not allocate the list store. After interning one
    ;; child, the first unused word is still inside the allocated capacity.
    (for [stored? (array false true)]
      (let
        [id
          (if stored?
            (ast.ast-id-list-intern-with-pools
              (& pools)
              (& (__tl_make-array scalar))
              1)
            0)]
        [bad
          (if stored?
            (+ id 2)
            1)]
        (for [ty (array (ast.AstType.Func id scalar) (ast.AstType.Tuple id))]
          (test.assert-true
            (ir.compiler-ir-return-storage-type-valid?
              bases
              count
              ty
              (&mut budget)
              8)
            "empty and interned lists are valid"))
        (for [ty (array (ast.AstType.Func bad scalar) (ast.AstType.Tuple bad))]
          (test.assert-false
            (ir.compiler-ir-return-storage-type-valid?
              bases
              count
              ty
              (&mut budget)
              8)
            "a missing or out-of-range list declines before dereference"))))))

(define (internal-callee) : ir.CompilerIrFunction
  (irt.func
    "function @make(output=%0:u64) -> u64 vars 1 abi return-storage internal-leading arg 0 bytes 24 output SretValue result u64 params (u64) source (-> SretValue) {
     entry:
       return %0
     }"))

(define (foreign-callee) : ir.CompilerIrExtern
  (match (irt.func
    "function @make(output=%0:u64) -> u64 vars 1 abi return-storage sysv arg 0 bytes 24 output SretValue result u64 params (u64) source (-> SretValue) {
     entry:
       return %0
     }")
    [(ir.CompilerIrFunction.Function name _ _ _ _ abi _)
      (match abi
        [(ir.CompilerIrFunctionAbi.ReturnStorage boxed)
          (let
            [source-signature (deref (& (deref boxed).source-signature))]
            (ir.CompilerIrExtern.Extern
              name
              name
              "make"
              source-signature
              (ast.AstExternAbi.C)
              name
              (ast.ast-extern-link-input-list-new)
              false
              (ir.CompilerIrReturnStorage.Some boxed)
              false
              (ir.CompilerIrGlobalStorage.Word)
              false))]
        [_
          (ir.CompilerIrExtern.Extern
            name
            name
            "invalid"
            (ast.AstType.Unit)
            (ast.AstExternAbi.C)
            name
            (ast.ast-extern-link-input-list-new)
            false
            (ir.CompilerIrReturnStorage.None)
            false
            (ir.CompilerIrGlobalStorage.Word)
            false)])]))

(define (caller [params : String] [body : String]) : ir.CompilerIrFunction
  (irt.func
    (str_cat.str-cat
      "function @caller("
      params
      ") -> unit vars 12 {\nentry:\n"
      body
      "\nreturn\n}")))

(define (foreign-value-callee [nullable? : bool]) : ir.CompilerIrExtern
  (match (foreign-callee)
    [(ir.CompilerIrExtern.Extern
        name
        source
        symbol
        signature
        abi
        symbol-id
        links
        provided
        storage
        body-available
        _
        cold?)
      (ir.CompilerIrExtern.Extern
        name
        source
        symbol
        (ast.AstType.CFunc
          (ast.ast-node-pool-context-type-push
            (ast.ast-node-pool-reader-context-current)
            signature)
          (if nullable?
            (ast.AstCFunctionMode.Nullable)
            (ast.AstCFunctionMode.NonNull)))
        abi
        symbol-id
        links
        provided
        storage
        body-available
        (ir.CompilerIrGlobalStorage.Word)
        cold?)]))

(define (private-body [tail : String]) : String
  (str_cat.str-cat
    "%0 = alloc SretValue\n%1 = alloc SretValue\n%2 = alloc SretValue\n%3 = addr_of %2 storage 3\n"
    tail))

;; declaration: 0=unavailable, 1=internal, 2=C, 3=known ordinary function.
(define (catalog [declaration : i64]) : ir.CompilerIrReturnStorageIndex
  (let
    [functions : ir.CompilerIrFunctionSeq
      (cond
        [(= declaration 1) (ir.compiler-ir-function-seq1 (& (internal-callee)))]
        [(= declaration 3)
          (ir.compiler-ir-function-seq1
            (&
              (irt.func
                "function @make(value=%0:u64) -> u64 vars 1 {
             entry:
               return %0
             }")))]
        [else (ir.compiler-ir-function-seq-empty)])]
    [externs : ir.CompilerIrExternSeq
      (cond
        [(= declaration 2) (ir.compiler-ir-extern-seq1 (foreign-callee))]
        ;; One symbol declared both as a function and as a CFunc data value:
        ;; conflicting evidence invalidates the whole catalog.
        [(= declaration 4)
          (ir.compiler-ir-extern-seq2
            (foreign-callee)
            (foreign-value-callee false))]
        ;; Two modules declaring the identical foreign function denote one
        ;; entity, exactly as a single declaration does.
        [(= declaration 7)
          (ir.compiler-ir-extern-seq2 (foreign-callee) (foreign-callee))]
        [(>= declaration 5)
          (ir.compiler-ir-extern-seq1 (foreign-value-callee (= declaration 6)))]
        [else (ir.compiler-ir-extern-seq-empty)])]
    [canonical-functions : ir.CompilerIrFunctionSeq
      (if (= declaration 1)
        (ir.compiler-ir-function-seq1 (& (internal-callee)))
        (ir.compiler-ir-function-seq-empty))]
    [canonical-externs : ir.CompilerIrExternSeq
      (cond
        [(= declaration 2) (ir.compiler-ir-extern-seq1 (foreign-callee))]
        [(= declaration 7)
          (ir.compiler-ir-extern-seq2 (foreign-callee) (foreign-callee))]
        [(>= declaration 5)
          (ir.compiler-ir-extern-seq1 (foreign-value-callee (= declaration 6)))]
        [else (ir.compiler-ir-extern-seq-empty)])]
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-reader-context-current)]
    [interns : ci.InternCompatState (ci.intern-compat-state-capture-active)]
    [canonical : ir.CompilerIrReturnStorageIndex
      (ir.compiler-ir-return-storage-index-claims
        (ast.ast-node-pool-context-type-segment-bases pools)
        (ir.compiler-ir-type-pool-count pools)
        canonical-functions
        canonical-externs)]
    [authority : ir.CompilerIrReturnStorageAuthority
      (ir.compiler-ir-return-storage-authority-capture
        pools
        interns
        0
        canonical)]
    (ir.compiler-ir-return-storage-index-authorized
      pools
      interns
      0
      functions
      externs
      authority)))

(define (proof-code [proof : storage.ReturnStorageProof]) : i64
  (match proof
    [(storage.ReturnStorageProof.Known _) 1]
    [(storage.ReturnStorageProof.Unavailable) 0]
    [(storage.ReturnStorageProof.Invalid _) -1]))

(define (case?
  [declaration : i64]
  [params : String]
  [body : String]
  [expected : i64]) : bool
  (let
    [source : ir.CompilerIrFunction (caller params body)]
    [context : ir.CompilerIrReturnStorageIndex (catalog declaration)]
    [bases : i64 (ast.ast-node-pool-reader-type-segment-bases)]
    (match source
      [(ir.CompilerIrFunction.Function _ params _ vars blocks abi _)
        (let
          [facts : storage.StorageFacts
            (storage.facts bases params abi blocks vars)]
          [seen : i64 0]
          [b : i64 0]
          [ok? : bool true]
          (while (< b facts.blocks.len)
            (begin
              (match (ir.compiler-ir-block-seq-ref facts.blocks b)
                [(ir.CompilerIrBlock.Block _ instrs)
                  (let
                    [i : i64 0]
                    (while (< i (ir.compiler-ir-instr-seq-count instrs))
                      (let
                        [instr : ir.CompilerIrInstr
                          (ir.compiler-ir-instr-seq-ref instrs i)]
                        (match (storage.marked-pointer instr)
                          [(ir.CompilerIrMaybeValue.No) unit]
                          [(ir.CompilerIrMaybeValue.Some _)
                            (set! seen (+ seen 1))
                            (set!
                              ok?
                              (and
                                ok?
                                (=
                                  expected
                                  (proof-code
                                    (storage.instruction-proof
                                      bases
                                      context
                                      facts
                                      instr)))))])
                        (set! i (+ i 1)))))])
              (set! b (+ b 1))))
          (and ok? (= seen 1)))])))

(define (authority-mutation-rejected? [mode : i64]) : bool
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-reader-context-current)]
    [interns : ci.InternCompatState (ci.intern-compat-state-capture-active)]
    [canonical-functions : ir.CompilerIrFunctionSeq
      (ir.compiler-ir-function-seq1 (& (internal-callee)))]
    [empty : ir.CompilerIrExternSeq (ir.compiler-ir-extern-seq-empty)]
    [canonical : ir.CompilerIrReturnStorageIndex
      (ir.compiler-ir-return-storage-index-claims
        (ast.ast-node-pool-context-type-segment-bases pools)
        (ir.compiler-ir-type-pool-count pools)
        canonical-functions
        empty)]
    [authority : ir.CompilerIrReturnStorageAuthority
      (ir.compiler-ir-return-storage-authority-capture
        pools
        interns
        0
        canonical)]
    [actual : ir.CompilerIrFunctionSeq
      (ir.compiler-ir-function-seq1
        (&
          (irt.func
            (cond
              [(= mode 0)
                "function @make(output=%0:u64) -> u64 vars 1 abi return-storage internal-leading arg 0 bytes 8 output SretValue result u64 params (u64) source (-> SretValue) {\nentry:\nreturn %0\n}"]
              [(= mode 1)
                "function @make(output=%0:u64) -> u64 vars 1 abi return-storage sysv arg 0 bytes 24 output SretValue result u64 params (u64) source (-> SretValue) {\nentry:\nreturn %0\n}"]
              [(= mode 2)
                "function @make(value=%0:i64, output=%1:u64) -> u64 vars 2 abi return-storage internal-leading arg 1 bytes 24 output SretValue result u64 params (i64 u64) source (-> SretValue) {\nentry:\nreturn %1\n}"]
              [else
                "function @make(output=%0:u64) -> u64 vars 1 abi return-storage internal-leading arg 0 bytes 24 output SretValue result u64 params (u64) source (-> SretValue) {\nentry:\nreturn %0\n}"]))))]
    [authority : ir.CompilerIrReturnStorageAuthority
      (if (>= mode 3)
        (match authority
          [(ir.CompilerIrReturnStorageAuthority.None)
            (ir.CompilerIrReturnStorageAuthority.None)]
          [(ir.CompilerIrReturnStorageAuthority.Invalid problem)
            (ir.CompilerIrReturnStorageAuthority.Invalid problem)]
          [(ir.CompilerIrReturnStorageAuthority.Captured boxed)
            (let
              [data : ir.CompilerIrReturnStorageAuthorityData
                (__tl-box-place boxed)]
              (cond
                [(= mode 3)
                  (set! data.intern-generation (+ data.intern-generation 1))]
                [(= mode 4)
                  (set! data.stamp.revision (+ data.stamp.revision 1))]
                [(= mode 5) (set! data.target 1)]
                [else unit])
              (ir.CompilerIrReturnStorageAuthority.Captured (box data)))])
        authority)]
    [result : ir.CompilerIrReturnStorageIndex
      (ir.compiler-ir-return-storage-index-authorized
        pools
        interns
        0
        actual
        empty
        authority)]
    (when
      (= mode 5)
      ;; The optimizer accepts either captured target. Emission requests
      ;; the actual target and must still reject the mismatch below.
      (let
        [neutral
          (ir.compiler-ir-return-storage-index-authorized
            pools
            interns
            -1
            actual
            empty
            authority)]
        (test.assert-true
          (string.eq neutral.problem "")
          "target-neutral optimization")))
    (string.eq
      result.problem
      (cond
        [(= mode 3) "stale return-storage source-name authority"]
        [(= mode 4) "stale return-storage type-pool authority"]
        [(= mode 5) "return-storage authority target mismatch"]
        [else "return-storage ABI differs from canonical lowering evidence"]))))

;; Unlike the independent mismatch fixtures, this models the actual producer:
;; the initial assertion and canonical-input record share one Box. Capture must
;; separate it before any later IR mutation.
(define (authority-box-isolated?) : bool
  (let
    [functions : ir.CompilerIrFunctionSeq
      (ir.compiler-ir-function-seq1 (& (internal-callee)))]
    [externs : ir.CompilerIrExternSeq (ir.compiler-ir-extern-seq-empty)]
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-reader-context-current)]
    [interns : ci.InternCompatState (ci.intern-compat-state-capture-active)]
    [canonical : ir.CompilerIrReturnStorageIndex
      (ir.compiler-ir-return-storage-index-claims
        (ast.ast-node-pool-context-type-segment-bases pools)
        (ir.compiler-ir-type-pool-count pools)
        functions
        externs)]
    [authority : ir.CompilerIrReturnStorageAuthority
      (ir.compiler-ir-return-storage-authority-capture
        pools
        interns
        0
        canonical)]
    (match (ir.compiler-ir-function-seq-ref functions 0)
      [(ir.CompilerIrFunction.Function _ _ _ _ _ abi _)
        (match abi
          [(ir.CompilerIrFunctionAbi.ReturnStorage boxed)
            (set! (deref boxed).bytes 8)]
          [_ unit])])
    (let
      [result : ir.CompilerIrReturnStorageIndex
        (ir.compiler-ir-return-storage-index-authorized
          pools
          interns
          0
          functions
          externs
          authority)]
      (string.eq
        result.problem
        "return-storage ABI differs from canonical lowering evidence"))))

(define (authority-snapshot-handoff?) : bool
  (let
    [functions : ir.CompilerIrFunctionSeq
      (ir.compiler-ir-function-seq1 (& (internal-callee)))]
    [externs : ir.CompilerIrExternSeq (ir.compiler-ir-extern-seq-empty)]
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-reader-context-current)]
    [interns : ci.InternCompatState (ci.intern-compat-state-capture-active)]
    [canonical : ir.CompilerIrReturnStorageIndex
      (ir.compiler-ir-return-storage-index-claims
        (ast.ast-node-pool-context-type-segment-bases pools)
        (ir.compiler-ir-type-pool-count pools)
        functions
        externs)]
    [authority : ir.CompilerIrReturnStorageAuthority
      (ir.compiler-ir-return-storage-authority-capture
        pools
        interns
        0
        canonical)]
    ;; A snapshot is another context over the same type storage and cursor:
    ;; the original authority remains valid through it.
    [snapshot : ast.AstNodePoolContext
      (ast.ast-node-pool-context-snapshot pools)]
    [through-snapshot : ir.CompilerIrReturnStorageIndex
      (ir.compiler-ir-return-storage-index-authorized
        snapshot
        interns
        0
        functions
        externs
        authority)]
    ;; A types-only copy is distinct storage with its own cursor. The
    ;; original authority is stale there until the checked handoff verifies
    ;; the identical canonical prefix and rehomes it.
    [copy : ast.AstNodePoolContext
      (ast.ast-node-pool-context-clone-types-only pools)]
    [before : ir.CompilerIrReturnStorageIndex
      (ir.compiler-ir-return-storage-index-authorized
        copy
        interns
        0
        functions
        externs
        authority)]
    [invalid-clone : ir.CompilerIrReturnStorageAuthority
      (ir.compiler-ir-clone-return-storage-authority
        copy
        (ir.clone-compiler-ir-return-storage-authority (& authority)))]
    [after-invalid-clone : ir.CompilerIrReturnStorageIndex
      (ir.compiler-ir-return-storage-index-authorized
        copy
        interns
        0
        functions
        externs
        invalid-clone)]
    [published : ir.CompilerIrProgram
      (ir.compiler-ir-program-after-type-copy
        pools
        copy
        (ir.CompilerIrProgram.Program
          (ir.compiler-ir-global-seq-empty)
          functions
          externs
          authority))]
    [ok : bool
      (and
        (= through-snapshot.len 1)
        (= (string.string-length through-snapshot.problem) 0)
        (string.eq before.problem "stale return-storage type-pool authority")
        (string.eq
          after-invalid-clone.problem
          "stale return-storage type-pool authority")
        (match published
          [(ir.CompilerIrProgram.Program
              _
              current-functions
              current-externs
              current-authority)
            (let
              [after : ir.CompilerIrReturnStorageIndex
                (ir.compiler-ir-return-storage-index-authorized
                  copy
                  interns
                  0
                  current-functions
                  current-externs
                  current-authority)]
              (and
                (= after.len 1)
                (= (string.string-length after.problem) 0)
                (let
                  [declaration (& (array-ref after.declarations 0))]
                  (match declaration.storage
                    [(ir.CompilerIrReturnStorage.Some _) true]
                    [_ false]))))]))]
    (ast.ast-node-pool-context-destroy-storage! copy)
    ok))

(define (malformed-indirect-type-rejected?) : bool
  (let
    [source : ir.CompilerIrFunction
      (caller "" (private-body "%4 = call_c* %6([sret arg 0] %3) : u64"))]
    [context : ir.CompilerIrReturnStorageIndex (catalog 2)]
    [bases : i64 (ast.ast-node-pool-reader-type-segment-bases)]
    (match source
      [(ir.CompilerIrFunction.Function _ _ _ vars blocks abi _)
        (let
          [params : ir.CompilerIrParamSeq
            (ir.compiler-ir-param-seq-append-one
              (ir.compiler-ir-param-seq-empty)
              (ir.CompilerIrParam.Param
                "bad"
                (ast.AstType.CFunc
                  9223372036854775807
                  (ast.AstCFunctionMode.NonNull))
                6))]
          [facts : storage.StorageFacts
            (storage.facts bases params abi blocks vars)]
          [instruction : ir.CompilerIrInstr
            (irt.instr "%4 = call_c* %6([sret arg 0] %3) : u64")]
          (=
            (proof-code
              (storage.instruction-proof bases context facts instruction))
            -1))])))

(define (return-storage-proof-self-test) : i64
  (cond
    [(not (case? 1 "" (private-body "%4 = call make([sret arg 0] %3) : u64") 1))
      1]
    [(not (case? 0 "" (private-body "%4 = call make([sret arg 0] %3) : u64") 0))
      2]
    [(not
        (case? 3 "" (private-body "%4 = call make([sret arg 0] %3) : u64") -1))
      3]
    [(not
        (case?
          1
          ""
          "%3 = mov 42 : u64\n%4 = call make([sret arg 0] %3) : u64"
          -1))
      4]
    [(not (case? 1 "scalar=%3:u64" "%4 = call make([sret arg 0] %3) : u64" -1))
      5]
    [(not
        (case?
          1
          ""
          "%2 = alloc SretValue\n%3 = addr_of %2 storage 1\n%4 = call make([sret arg 0] %3) : u64"
          -1))
      6]
    [(not
        (case?
          1
          ""
          "%0 = alloc WrongValue\n%1 = alloc WrongValue\n%2 = alloc WrongValue\n%3 = addr_of %2 storage 3\n%4 = call make([sret arg 0] %3) : u64"
          -1))
      7]
    [(not
        (case?
          1
          ""
          (private-body
            "%5 = gep %3, 0 : u8\n%4 = call make([sret arg 0] %5) : u64")
          1))
      8]
    [(not
        (case?
          1
          ""
          (private-body
            "%5 = gep %3, 1 : u8\n%4 = call make([sret arg 0] %5) : u64")
          -1))
      9]
    [(not
        (case?
          1
          ""
          (private-body "%4 = call make([sret arg 1] 0, %3) : u64")
          -1))
      10]
    [(not
        (case?
          1
          ""
          (private-body "%4 = call make([sret arg 0] %3, 0) : u64")
          -1))
      11]
    [(not
        (case? 1 "" (private-body "%4 = call make([sret arg 0] %3) : f64") -1))
      12]
    [(not (case? 2 "" (private-body "%4 = call make([sret arg 0] %3) : u64") 1))
      13]
    [(not
        (case?
          2
          "f=%6:(CFunc non-null (-> SretValue))"
          (private-body "%4 = call_c* %6([sret arg 0] %3) : u64")
          1))
      14]
    [(not
        (case?
          2
          "f=%6:(CFunc non-null (-> i64))"
          (private-body "%4 = call_c* %6([sret arg 0] %3) : u64")
          -1))
      15]
    [(not
        (case?
          2
          "f=%6:u64"
          (private-body "%4 = call_c* %6([sret arg 0] %3) : u64")
          -1))
      16]
    [(not
        (case?
          2
          "f=%6:(CFunc nullable (-> SretValue))"
          (private-body "%4 = call_c* %6([sret arg 0] %3) : u64")
          -1))
      17]
    [(not
        (case?
          2
          "f=%6:(CFunc non-null (-> SretValue))"
          (private-body "%4 = call* %6([sret arg 0] %3) : u64")
          -1))
      18]
    [(not
        (case?
          2
          "f=%6:u64"
          (private-body
            "%7 = cast %6 : u64 to (CFunc non-null (-> SretValue))\n%4 = call_c* %7([sret arg 0] %3) : u64")
          0))
      19]
    [(not
        (case?
          1
          ""
          (private-body
            "%5 = mov %3 : u64\n%4 = call make([sret arg 0] %5) : u64")
          1))
      20]
    ;; Adjacent independent slots do not establish an allocation extent.
    [(not
        (case?
          1
          ""
          "%0 = alloc SretValue\n%1 = alloc SretValue\n%2 = alloc SretValue\n%3 = addr_of %2\n%4 = call make([sret arg 0] %3) : u64"
          0))
      21]
    [(not
        (case?
          1
          ""
          (private-body
            "%5 = addr_of %1\n%4 = call make([sret arg 0] %3) : u64")
          -1))
      22]
    [(not
        (case?
          1
          ""
          (private-body
            "%5 = mov %0 : u64\n%4 = call make([sret arg 0] %3) : u64")
          -1))
      23]
    [(not
        (case?
          1
          ""
          "%0 = alloc SretValue\n%1 = alloc SretValue\n%2 = alloc SretValue\n%3 = addr_of %2 storage 4\n%4 = call make([sret arg 0] %3) : u64"
          -1))
      24]
    [(not (authority-mutation-rejected? 0)) 25]
    [(not (authority-mutation-rejected? 1)) 26]
    [(not (authority-mutation-rejected? 2)) 27]
    [(not (authority-mutation-rejected? 3)) 28]
    [(not (authority-mutation-rejected? 4)) 29]
    [(not (authority-mutation-rejected? 5)) 30]
    [(not (authority-box-isolated?)) 31]
    [(not (authority-snapshot-handoff?)) 32]
    [(not
        (case?
          4
          "f=%6:(CFunc non-null (-> SretValue))"
          (private-body "%4 = call_c* %6([sret arg 0] %3) : u64")
          -1))
      33]
    [(not
        (case?
          5
          ""
          (private-body "%4 = call_c* @make([sret arg 0] %3) : u64")
          1))
      34]
    [(not
        (case?
          5
          ""
          (private-body
            "%6 = mov @make : (CFunc non-null (-> SretValue))\n%4 = call_c* %6([sret arg 0] %3) : u64")
          1))
      35]
    [(not
        (case? 5 "" (private-body "%4 = call make([sret arg 0] %3) : u64") -1))
      36]
    [(not
        (case?
          6
          ""
          (private-body "%4 = call_c* @make([sret arg 0] %3) : u64")
          -1))
      37]
    [(not
        (case?
          5
          "f=%6:(CFunc non-null (-> SretValue))"
          (private-body "%4 = call_c* %6([sret arg 0] %3) : u64")
          1))
      38]
    [(not (malformed-indirect-type-rejected?)) 39]
    [(not
        (case?
          7
          "f=%6:(CFunc non-null (-> SretValue))"
          (private-body "%4 = call_c* %6([sret arg 0] %3) : u64")
          1))
      40]
    [(not (case? 7 "" (private-body "%4 = call make([sret arg 0] %3) : u64") 1))
      41]
    [else 42]))

(test
  return-storage-signatures-and-ranges
  (test.assert-i64-eq
    (return-storage-proof-self-test)
    42
    "return storage signatures and ranges"))

(define (incoming-identity-range? [body : String] [var : i64]) : bool
  (match (irt.func
    (str_cat.str-cat
      "function @identity(output=%0:u64, other=%1:u64) -> u64 vars 8 abi return-storage internal-leading arg 0 bytes 24 output SretValue result u64 params (u64 u64) source (-> u64 SretValue) {\nentry:\n"
      body
      "\nreturn %0\n}"))
    [(ir.CompilerIrFunction.Function _ params _ vars blocks abi _)
      (let
        [facts : storage.StorageFacts
          (storage.facts
            (ast.ast-node-pool-reader-type-segment-bases)
            params
            abi
            blocks
            vars)]
        [budget : i64 256]
        (match (storage.range facts (ir.CompilerIrValue.Var var) (&mut budget))
          [(storage.StorageRange.Range root bytes)
            (and (= root -1) (= bytes 24))]
          [_ false]))]))

(test
  return-storage-identity-moves
  (test.assert-true
    (incoming-identity-range? "%0 = mov %0 : u64\n%0 = mov %0 : u64" 0)
    "full-width self copies retain the incoming output address")
  (test.assert-false
    (incoming-identity-range? "%2 = mov %0 : u64\n%2 = mov %2 : u64" 2)
    "local aliases retain the single-definition requirement")
  (test.assert-true
    (case?
      1
      ""
      (private-body "%3 = mov %3 : u64\n%4 = call make([sret arg 0] %3) : u64")
      -1)
    "local output ranges retain the single-definition requirement")
  (test.assert-false
    (incoming-identity-range? "%0 = mov %1 : u64" 0)
    "a different parameter replaces the hidden address")
  (test.assert-false
    (incoming-identity-range? "%0 = mov 0 : u64\n%0 = mov %0 : u64" 0)
    "identity copies cannot hide a real overwrite")
  (test.assert-false
    (incoming-identity-range? "%0 = mov %0 : u32" 0)
    "a narrowing self move remains a definition")
  (test.assert-false
    (incoming-identity-range? "%2 = mov %2 : u64" 2)
    "identity copies cannot initialize an undefined pointer")
  (test.assert-false
    (incoming-identity-range? "%2 = gep %0, 8 : u8\n%2 = mov %2 : u64" 2)
    "identity copies cannot turn an interior pointer into the output root"))

(define (global-addr-sret-case-code
  [program-text : String]
  [caller-index : i64]) : i64
  (match (irt.program program-text)
    [(ir.CompilerIrProgram.Program globals functions externs _)
      (let
        [pools : ast.AstNodePoolContext
          (ast.ast-node-pool-reader-context-current)]
        [bases : i64 (ast.ast-node-pool-context-type-segment-bases pools)]
        [interns : ci.InternCompatState (ci.intern-compat-state-capture-active)]
        [canonical : ir.CompilerIrReturnStorageIndex
          (ir.compiler-ir-return-storage-index-claims
            bases
            (ir.compiler-ir-type-pool-count pools)
            (& functions)
            (& externs))]
        [authority : ir.CompilerIrReturnStorageAuthority
          (ir.compiler-ir-return-storage-authority-capture
            pools
            interns
            0
            canonical)]
        [index : ir.CompilerIrReturnStorageIndex
          (ir.compiler-ir-return-storage-index-authorized
            pools
            interns
            0
            functions
            externs
            authority)]
        [cells : storage.GlobalCells (storage.global-cells-build (& globals))]
        (match (ir.compiler-ir-function-seq-ref functions caller-index)
          [(ir.CompilerIrFunction.Function _ params _ vars blocks abi _)
            (let
              [facts : storage.StorageFacts
                (storage.facts bases params abi blocks vars)]
              [code : i64 0]
              [b : i64 0]
              (while (< b facts.blocks.len)
                (match (ir.compiler-ir-block-seq-ref facts.blocks b)
                  [(ir.CompilerIrBlock.Block _ instrs)
                    (let
                      [i : i64 0]
                      (while (< i (ir.compiler-ir-instr-seq-count instrs))
                        (let
                          [instr : ir.CompilerIrInstr
                            (ir.compiler-ir-instr-seq-ref instrs i)]
                          (match (storage.marked-pointer (& instr))
                            [(ir.CompilerIrMaybeValue.Some _)
                              (set!
                                code
                                (proof-code
                                  (storage.instruction-proof-with-globals
                                    bases
                                    (& index)
                                    (& facts)
                                    (& cells)
                                    (& instr))))]
                            [(ir.CompilerIrMaybeValue.No) unit])
                          (set! i (+ i 1)))))])
                (set! b (+ b 1)))
              code)]))]))

(test
  return-storage-global-addr-sret-bounds
  (test.assert-i64-eq
    (global-addr-sret-case-code
      "global @ok_inline : SretValue = runtime-init@make inline 24 8
       function @make(out=%0:u64) -> u64 vars 2 abi return-storage internal-leading arg 0 bytes 24 align 8 output SretValue result u64 params (u64) source (-> SretValue) {
       entry:
         return %0
       }
       function @caller() -> u64 vars 3 {
       entry:
         %0 = mov &@ok_inline : u64
         %1 = call make([sret arg 0] %0) : u64
         return %1
       }"
      1)
    1
    "matching inline global cell proves GlobalAddr sret call")
  (test.assert-i64-eq
    (global-addr-sret-case-code
      "global @word_cell : i64 = 0
       function @make(out=%0:u64) -> u64 vars 2 abi return-storage internal-leading arg 0 bytes 24 align 8 output SretValue result u64 params (u64) source (-> SretValue) {
       entry:
         return %0
       }
       function @caller() -> u64 vars 3 {
       entry:
         %0 = mov &@word_cell : u64
         %1 = call make([sret arg 0] %0) : u64
         return %1
       }"
      1)
    -1
    "Word global cell is rejected as GlobalAddr sret operand")
  (test.assert-i64-eq
    (global-addr-sret-case-code
      "global @small_inline : SretValue = runtime-init@small inline 16 8
       function @make(out=%0:u64) -> u64 vars 2 abi return-storage internal-leading arg 0 bytes 24 align 8 output SretValue result u64 params (u64) source (-> SretValue) {
       entry:
         return %0
       }
       function @caller() -> u64 vars 3 {
       entry:
         %0 = mov &@small_inline : u64
         %1 = call make([sret arg 0] %0) : u64
         return %1
       }"
      1)
    -1
    "undersized inline global cell is rejected as GlobalAddr sret operand")
  (test.assert-i64-eq
    (global-addr-sret-case-code
      "global @align8_inline : SretValue = runtime-init@make inline 32 8
       function @make(out=%0:u64) -> u64 vars 2 abi return-storage internal-leading arg 0 bytes 32 align 16 output SretValue result u64 params (u64) source (-> SretValue) {
       entry:
         return %0
       }
       function @caller() -> u64 vars 3 {
       entry:
         %0 = mov &@align8_inline : u64
         %1 = call make([sret arg 0] %0) : u64
         return %1
       }"
      1)
    -1
    "under-aligned inline global cell is rejected as GlobalAddr sret operand")
  (test.assert-i64-eq
    (global-addr-sret-case-code
      "global @ok_inline : SretValue = runtime-init@make inline 24 8
       global @word_cell : i64 = 0
       function @make(out=%0:u64) -> u64 vars 2 abi return-storage internal-leading arg 0 bytes 24 align 8 output SretValue result u64 params (u64) source (-> SretValue) {
       entry:
         return %0
       }
       function @caller(cond=%0:bool) -> u64 vars 4 {
       entry:
         %1 = select %0, &@ok_inline, &@word_cell lanes 0 : u64
         %2 = call make([sret arg 0] %1) : u64
         return %2
       }"
      1)
    -1
    "select mixing inline and Word global cells is rejected"))