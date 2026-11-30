;; Proofs for the untrusted Sret call-argument role. Declarations are taken
;; from the current IR revision; storage facts are derived from the caller.
(import compiler_ir_types as ir)
(import compiler_ast_types as ast)
(import compiler_owned_view as owned_view)
(import stdlib.string)
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as names)

(defenum ReturnStorageProof
  (Unavailable)
  (Invalid String)
  (Known (Box ir.CompilerIrReturnStorageAbi)))

(defenum StorageRange
  (Unknown)
  (Unproven)
  (Range i64 i64)
  (GlobalCell i64 i64))

;; Map of program-level inline global cells (`symbol-id -> slot`) so return-
;; storage verification can reject `GlobalAddr` sret operands that name a word
;; global, an unknown symbol, or an inline cell smaller/less-aligned than the
;; callee's ABI.
(defstruct GlobalCells
  (present? bool)
  (index names.Map)
  (sizes (__tl_dyn-array i64))
  (aligns (__tl_dyn-array i64)))

(define (global-cells-none) : GlobalCells
  (GlobalCells
    false
    (names.with-capacity 1)
    (__tl_make-array i64 0)
    (__tl_make-array i64 0)))

(define (global-cells-build [globals : (& globals ir.CompilerIrGlobalSeq)]) : GlobalCells
  (let
    [count : i64 0]
    [i : i64 0]
    [index : names.Map (names.with-capacity (+ (* globals.len 2) 1))]
    [sizes : (__tl_dyn-array i64) (__tl_make-array i64 globals.len)]
    [aligns : (__tl_dyn-array i64) (__tl_make-array i64 globals.len)]
    (while (< i globals.len)
      (match (ir.compiler-ir-global-seq-borrow globals i)
        [(ir.CompilerIrGlobal.Global
          name
          _
          _
          (ir.CompilerIrGlobalStorage.Inline size align))
          (names.insert-ref! (&mut index) (ir.compiler-ir-symbol-id name) count)
          (set! (array-ref sizes count) size)
          (set! (array-ref aligns count) align)
          (set! count (+ count 1))]
        [_ unit])
      (set! i (+ i 1)))
    (GlobalCells true index sizes aligns)))

(define (global-cell-inline?
  [globals : (& globals GlobalCells)]
  [symbol-id : i64]) : bool
  (if (not globals.present?)
    true
    (names.contains? (& globals.index) symbol-id)))

(defstruct StorageFacts
  (bases i64)
  (blocks ir.CompilerIrBlockSeq)
  (params ir.CompilerIrParamSeq)
  (abi ir.CompilerIrFunctionAbi)
  (definition-block (__tl_dyn-array i64))
  (definition-pos (__tl_dyn-array i64))
  (definition-count (__tl_dyn-array i64))
  (storage-owner (__tl_dyn-array i64))
  (storage-words (__tl_dyn-array i64))
  (storage-invalid (__tl_dyn-array bool)))

(defstruct DeclaredExtent
  (block i64)
  (pos i64)
  (dst i64)
  (source i64)
  (words i64))

(define (facts
  [bases : i64]
  [params : ir.CompilerIrParamSeq]
  [abi : ir.CompilerIrFunctionAbi]
  [blocks : ir.CompilerIrBlockList]
  [vars : i64]) : StorageFacts
  (let
    [dense : ir.CompilerIrBlockSeq (ir.compiler-ir-block-list-seq blocks)]
    [hidden-return-var : i64
      (match (& abi)
        [(ir.CompilerIrFunctionAbi.ReturnStorage boxed)
          (if (and (>= boxed.index 0) (< boxed.index params.len))
            (match (ir.compiler-ir-param-seq-borrow (& params) boxed.index)
              [(ir.CompilerIrParam.Param _ _ hidden) hidden])
            -1)]
        [_ -1])]
    [out : StorageFacts
      (StorageFacts
        bases
        dense
        params
        abi
        (__tl_make-array i64 vars)
        (__tl_make-array i64 vars)
        (__tl_make-array i64 vars)
        (__tl_make-array i64 0)
        (__tl_make-array i64 0)
        (__tl_make-array bool 0))]
    [extents : (__tl_dyn-array DeclaredExtent)
      (__tl_make-array DeclaredExtent 0)]
    [extent-count : i64 0]
    [i : i64 0]
    (while (< i out.params.len)
      (begin
        (match (ir.compiler-ir-param-seq-borrow out.params i)
          [(ir.CompilerIrParam.Param _ _ var)
            (when
              (and (>= var 0) (< var vars))
              (set!
                (array-ref out.definition-count var)
                (+ 1 (array-ref out.definition-count var)))
              (set! (array-ref out.definition-block var) -1)
              (set! (array-ref out.definition-pos var) i))])
        (set! i (+ i 1))))
    (set! i 0)
    (while (< i out.blocks.len)
      (begin
        (match (ir.compiler-ir-block-seq-borrow out.blocks i)
          [(ir.CompilerIrBlock.Block _ instrs)
            (let
              [count : i64 (ir.compiler-ir-instr-seq-count instrs)]
              [p : i64 0]
              (while (< p count)
                (let
                  [instr (ir.compiler-ir-instr-seq-borrow instrs p)]
                  [dst : i64 (ir.compiler-ir-instr-dst instr)]
                  ;; Final IR may be mutable. Tail-recursion conversion can
                  ;; leave a full-width self copy of the hidden output pointer;
                  ;; it preserves its bits, rather than defining a new address.
                  ;; Only the incoming output has a guaranteed initial value
                  ;; at every use. Other variables retain the single-definition
                  ;; rule, including aliases and local allocation addresses.
                  [identity? : bool
                    (and
                      (>= hidden-return-var 0)
                      (= dst hidden-return-var)
                      (match instr
                        [(ir.CompilerIrInstr.Mov
                            target
                            (ir.CompilerIrValue.Var source)
                            (ast.AstType.U64))
                          (= target source)]
                        [_ false]))]
                  (when
                    (>= dst 0)
                    (match instr
                      [(ir.CompilerIrInstr.AddrOf addr-dst addr-source words)
                        (unless
                          (= words 0)
                          (when
                            (= extent-count (array-length extents))
                            (let
                              [next-cap : i64
                                (if (= extent-count 0)
                                  8
                                  (* extent-count 2))]
                              [grown : (__tl_dyn-array DeclaredExtent)
                                (__tl_make-array DeclaredExtent next-cap)]
                              [k : i64 0]
                              (while (< k extent-count)
                                (set! (array-ref grown k) (array-ref extents k))
                                (set! k (+ k 1)))
                              (set! extents grown)))
                          (set!
                            (array-ref extents extent-count)
                            (DeclaredExtent i p addr-dst addr-source words))
                          (set! extent-count (+ extent-count 1)))]
                      [_ unit]))
                  (when
                    (and (>= dst 0) (< dst vars) (not identity?))
                    (set!
                      (array-ref out.definition-count dst)
                      (+ 1 (array-ref out.definition-count dst)))
                    (set! (array-ref out.definition-block dst) i)
                    (set! (array-ref out.definition-pos dst) p))
                  (set! p (+ p 1)))))])
        (set! i (+ i 1))))
    ;; With no declared extent, the three storage tables stay zero-length and
    ;; neither pass runs.
    (when
      (> extent-count 0)
      (set! out.storage-owner (__tl_make-array i64 vars))
      (set! out.storage-words (__tl_make-array i64 vars))
      (set! out.storage-invalid (__tl_make-array bool vars))
      (storage-facts! (&mut out) (& extents) extent-count))
    out))

;; A positive AddrOf extent declares one object over exactly these slots.
;; Adjacency alone never establishes ownership of an earlier independent slot.
;; The declaration must sit immediately after its complete physical run.
;; Returns true when at least one `storage-owner` slot was claimed.
(define (storage-declare!
  [facts : (&mut facts StorageFacts)]
  [instrs : (& instrs ir.CompilerIrInstrSeq)]
  [position : i64]
  [dst : i64]
  [source : i64]
  [words : i64]) : bool
  (if (not (single? facts dst))
    false
    (begin
      (set! (array-ref facts.storage-words dst) words)
      (if (= words 0)
        false
        (if (or
          (< words 0)
          (> words position)
          (> words (+ source 1))
          (not (single? facts source))
          (> words 1152921504606846975))
          (begin
            (set! (array-ref facts.storage-invalid dst) true)
            false)
          (let
            [last (ir.compiler-ir-instr-seq-borrow instrs (- position 1))]
            [i : i64 0]
            [valid? : bool true]
            (while (and valid? (< i words))
              (let
                [slot : i64 (- source i)]
                [part
                  (ir.compiler-ir-instr-seq-borrow instrs (- (- position 1) i))]
                [same? : bool
                  (match part
                    [(ir.CompilerIrInstr.Alloc var ty)
                      (and
                        (= var slot)
                        (single? facts slot)
                        (match last
                          [(ir.CompilerIrInstr.Alloc _ expected)
                            (ast.ast-type-eq-with-seg-bases?
                              facts.bases
                              (ast.clone-ast-type ty)
                              (ast.clone-ast-type expected))]
                          [_ false]))]
                    [_ false])]
                (unless same? (set! valid? false))
                (set! i (+ i 1))))
            (if (not valid?)
              (begin
                (set! (array-ref facts.storage-invalid dst) true)
                false)
              (begin
                (set! i 0)
                (while (< i words)
                  (let
                    [slot : i64 (- source i)]
                    [previous : i64 (array-ref facts.storage-owner slot)]
                    (when
                      (and (> previous 0) (not (= previous (+ dst 1))))
                      (set!
                        (array-ref facts.storage-invalid (- previous 1))
                        true)
                      (set! (array-ref facts.storage-invalid dst) true))
                    (set! (array-ref facts.storage-owner slot) (+ dst 1))
                    (set! i (+ i 1))))
                true))))))))

;; A claimed storage slot cannot simultaneously be an independent scalar
;; value. Ordinary aliases created with AddrOf are checked separately below.
(define (storage-value-use! [facts : (&mut facts StorageFacts)] [var : i64]) : unit
  (when
    (and (>= var 0) (< var (array-length facts.storage-owner)))
    (let
      [owner : i64 (array-ref facts.storage-owner var)]
      (when
        (> owner 0)
        (set! (array-ref facts.storage-invalid (- owner 1)) true)))))

(define (storage-facts!
  [facts : (&mut facts StorageFacts)]
  [extents : (& extents (__tl_dyn-array DeclaredExtent))]
  [extent-count : i64]) : unit
  (let
    [blocks : ir.CompilerIrBlockSeq
      (owned_view.compiler-owned-reference-shared-view (& facts.blocks))]
    [claimed? : bool false]
    [e : i64 0]
    ;; Pass 0: declare only the recorded non-zero AddrOf extents directly
    ;; without rescanning every instruction in the function.
    (while (< e extent-count)
      (let
        [ext : DeclaredExtent (array-ref extents e)]
        (match (ir.compiler-ir-block-seq-borrow blocks ext.block)
          [(ir.CompilerIrBlock.Block _ instrs)
            (when
              (storage-declare!
                facts
                instrs
                ext.pos
                ext.dst
                ext.source
                ext.words)
              (set! claimed? true))])
        (set! e (+ e 1))))
    ;; Pass 1 only reads `storage-owner`; if no extent claimed any slot,
    ;; nothing can be invalidated by value uses.
    (when
      claimed?
      (let
        [ids : ir.CompilerIrIdList (ir.compiler-ir-id-list-new)]
        [b : i64 0]
        (while (< b facts.blocks.len)
          (match (ir.compiler-ir-block-seq-borrow blocks b)
            [(ir.CompilerIrBlock.Block _ instrs)
              (let
                [count : i64 (ir.compiler-ir-instr-seq-count instrs)]
                [i : i64 0]
                (while (< i count)
                  (let
                    [instr (ir.compiler-ir-instr-seq-borrow instrs i)]
                    (match instr
                      [(ir.CompilerIrInstr.AddrOf dst source _)
                        (when
                          (and
                            (>= source 0)
                            (< source (array-length facts.storage-owner)))
                          (let
                            [owner : i64 (array-ref facts.storage-owner source)]
                            (when
                              (and (> owner 0) (not (= owner (+ dst 1))))
                              (set!
                                (array-ref facts.storage-invalid (- owner 1))
                                true))))]
                      [_
                        (let
                          [short : ir.CompilerIrShortVarUses
                            (ir.compiler-ir-instr-short-var-uses instr)]
                          (if short.fits?
                            (begin
                              (when
                                (>= short.first 0)
                                (storage-value-use! facts short.first))
                              (when
                                (>= short.second 0)
                                (storage-value-use! facts short.second)))
                            (begin
                              (set! ids.len 0)
                              (ir.compiler-ir-instr-complex-use-var-ids-into!
                                instr
                                (&mut ids))
                              (for [id (& ids)]
                                (storage-value-use! facts (deref id))))))])
                    (set! i (+ i 1)))))])
          (set! b (+ b 1)))))))

(define (single? [facts : (& facts StorageFacts)] [var : i64]) : bool
  (and
    (>= var 0)
    (< var (array-length facts.definition-count))
    (= (array-ref facts.definition-count var) 1)))

(define (incoming-range [facts : (& facts StorageFacts)] [var : i64]) : StorageRange
  (match (& facts.abi)
    [(ir.CompilerIrFunctionAbi.ReturnStorage boxed)
      (if (and (>= boxed.index 0) (< boxed.index facts.params.len))
        (match (ir.compiler-ir-param-seq-borrow (& facts.params) boxed.index)
          [(ir.CompilerIrParam.Param _ _ hidden)
            (if (= hidden var)
              (StorageRange.Range (- 0 (+ var 1)) boxed.bytes)
              (StorageRange.Unknown))])
        (StorageRange.Unknown))]
    [_ (StorageRange.Unknown)]))

(define (addressed-range
  [facts : (& facts StorageFacts)]
  [dst : i64]
  [source : i64]) : StorageRange
  (if (or (not (single? facts dst)) (not (single? facts source)))
    (StorageRange.Unknown)
    (if (>= dst (array-length facts.storage-words))
      (StorageRange.Unproven)
      (let
        [words : i64 (array-ref facts.storage-words dst)]
        (cond
          [(array-ref facts.storage-invalid dst) (StorageRange.Unknown)]
          [(= words 0) (StorageRange.Unproven)]
          [(> words 0) (StorageRange.Range source (* words 8))]
          [else (StorageRange.Unknown)])))))

(define (range-output?
  [facts : (& facts StorageFacts)]
  [root : i64]
  [output : ast.AstType]) : bool
  (if (< root 0)
    (let
      [facts : StorageFacts
        (owned_view.compiler-owned-reference-shared-view facts)]
      (match facts.abi
        [(ir.CompilerIrFunctionAbi.ReturnStorage boxed)
          (let
            [abi : ir.CompilerIrReturnStorageAbi
              (ir.compiler-ir-box-shared-view boxed)]
            (ast.ast-type-abi-eq-with-seg-bases? facts.bases output abi.output))]
        [_ false]))
    (if (not (single? facts root))
      false
      (let
        [block : i64 (array-ref facts.definition-block root)]
        [position : i64 (array-ref facts.definition-pos root)]
        (if (< block 0)
          false
          (match (ir.compiler-ir-block-seq-ref facts.blocks block)
            [(ir.CompilerIrBlock.Block _ instrs)
              (match (ir.compiler-ir-instr-seq-ref instrs position)
                [(ir.CompilerIrInstr.Alloc _ ty)
                  (ast.ast-type-abi-eq-with-seg-bases? facts.bases output ty)]
                [_ false])]))))))

;; The range of a join: one exact range when every arm has it. Arms that are
;; all storage pointers but share no single declared extent prove no range, and
;; the call keeps no storage claim (Unproven); an arm that is not a storage
;; pointer makes the join one too (Unknown).
(define (range-join [left : StorageRange] [right : StorageRange]) : StorageRange
  (match left
    [(StorageRange.Unknown) (StorageRange.Unknown)]
    [(StorageRange.Unproven)
      (match right
        [(StorageRange.Unknown) (StorageRange.Unknown)]
        [_ (StorageRange.Unproven)])]
    [(StorageRange.Range root bytes)
      (match right
        [(StorageRange.Range other count)
          (if (and (= root other) (= bytes count))
            (StorageRange.Range root bytes)
            (StorageRange.Unproven))]
        [(StorageRange.Unproven) (StorageRange.Unproven)]
        [(StorageRange.GlobalCell _ _) (StorageRange.Unknown)]
        [(StorageRange.Unknown) (StorageRange.Unknown)])]
    [(StorageRange.GlobalCell bytes align)
      (match right
        [(StorageRange.GlobalCell other-bytes other-align)
          (StorageRange.GlobalCell
            (if (< bytes other-bytes)
              bytes
              other-bytes)
            (if (< align other-align)
              align
              other-align))]
        [(StorageRange.Unproven) (StorageRange.Unproven)]
        [(StorageRange.Range _ _) (StorageRange.Unknown)]
        [(StorageRange.Unknown) (StorageRange.Unknown)])]))

;; The budget is shared across branches, not reset at each recursive edge.
;; Exhaustion supplies no proof. Phi/Select keep a range only when every arm
;; has the same one (`range-join`), and GEP admits only zero offsets; interior
;; pointers cannot borrow root capacity.
(define (range-with-globals
  [facts : (& facts StorageFacts)]
  [globals : (& globals GlobalCells)]
  [value : ir.CompilerIrValue]
  [budget : (&mut budget i64)]) : StorageRange
  (if (<= (deref budget) 0)
    (StorageRange.Unknown)
    (begin
      (set! (deref budget) (- (deref budget) 1))
      (match value
        [(ir.CompilerIrValue.Var var)
          (if (not (single? facts var))
            (StorageRange.Unknown)
            (let
              [block : i64 (array-ref facts.definition-block var)]
              [position : i64 (array-ref facts.definition-pos var)]
              (if (< block 0)
                (incoming-range facts var)
                (match (ir.compiler-ir-block-seq-ref facts.blocks block)
                  [(ir.CompilerIrBlock.Block _ instrs)
                    (match (ir.compiler-ir-instr-seq-ref instrs position)
                      [(ir.CompilerIrInstr.AddrOf dst source _storage-words)
                        (addressed-range facts dst source)]
                      [(ir.CompilerIrInstr.Mov _ source _)
                        (range-with-globals facts globals source budget)]
                      [(ir.CompilerIrInstr.Cast _ source from to)
                        (if (ir.compiler-ir-storage-address-cast?
                          (& from)
                          (& to))
                          (range-with-globals facts globals source budget)
                          (StorageRange.Unknown))]
                      [(ir.CompilerIrInstr.Gep _ base offset _)
                        (if (match offset
                          [(ir.CompilerIrValue.I64 n) (= n 0)]
                          [_ false])
                          (range-with-globals facts globals base budget)
                          (StorageRange.Unknown))]
                      [(ir.CompilerIrInstr.Phi _ inputs _)
                        (if (<= inputs.len 0)
                          (StorageRange.Unknown)
                          (let
                            [first : ir.CompilerIrPhiInput
                              (ir.compiler-ir-phi-input-seq-ref inputs 0)]
                            [found : StorageRange
                              (range-with-globals
                                facts
                                globals
                                first.value
                                budget)]
                            [i : i64 1]
                            (while (and (< i inputs.len) (> (deref budget) 0))
                              (let
                                [input : ir.CompilerIrPhiInput
                                  (ir.compiler-ir-phi-input-seq-ref inputs i)]
                                (set!
                                  found
                                  (range-join
                                    found
                                    (range-with-globals
                                      facts
                                      globals
                                      input.value
                                      budget)))
                                (set! i (+ i 1))))
                            (if (= i inputs.len)
                              found
                              (StorageRange.Unknown))))]
                      [(ir.CompilerIrInstr.Select boxed)
                        (let
                          [left
                            (ir.compiler-ir-box-field-shared-view boxed on-true)]
                          [right
                            (ir.compiler-ir-box-field-shared-view
                              boxed
                              on-false)]
                          (range-join
                            (range-with-globals facts globals left budget)
                            (range-with-globals facts globals right budget)))]
                      [_ (StorageRange.Unknown)])]))))]
        ;; When program globals are in scope, a `GlobalAddr` proves storage
        ;; only if it names an `Inline` global cell whose size and alignment
        ;; can be checked against the callee ABI.
        [(ir.CompilerIrValue.GlobalAddr sym)
          (if (not globals.present?)
            (StorageRange.Unproven)
            (match (names.get (& globals.index) (ir.compiler-ir-symbol-id sym))
              [(names.LookupFound slot)
                (StorageRange.GlobalCell
                  (array-ref globals.sizes slot)
                  (array-ref globals.aligns slot))]
              [(names.LookupMissing) (StorageRange.Unknown)]))]
        [_ (StorageRange.Unknown)]))))

(define (range
  [facts : (& facts StorageFacts)]
  [value : ir.CompilerIrValue]
  [budget : (&mut budget i64)]) : StorageRange
  (let
    [empty : GlobalCells (global-cells-none)]
    (range-with-globals facts (& empty) value budget)))

(define (call-shape
  [bases : i64]
  [args : (& args ir.CompilerIrCallArgs)]
  [result : ast.AstType]
  [declaration : (Box ir.CompilerIrReturnStorageAbi)]) : ReturnStorageProof
  (let
    [args : ir.CompilerIrCallArgs
      (owned_view.compiler-owned-reference-shared-view args)]
    [abi : ir.CompilerIrReturnStorageAbi
      (ir.compiler-ir-box-shared-view declaration)]
    (match args
      [(ir.CompilerIrCallArgs.Sret values index)
        (cond
          [(not (= index abi.index))
            (ReturnStorageProof.Invalid
              "sret argument position differs from callee ABI")]
          [(not
              (=
                (array-length values)
                (ast.ast-type-list-len abi.physical-params)))
            (ReturnStorageProof.Invalid
              "sret physical argument count differs from callee ABI")]
          [(not
              (ast.ast-type-abi-eq-with-seg-bases?
                bases
                result
                abi.physical-result))
            (ReturnStorageProof.Invalid
              "sret physical result differs from callee ABI")]
          [else (ReturnStorageProof.Known declaration)])]
      [_ (ReturnStorageProof.Unavailable)])))

(define (direct
  [bases : i64]
  [catalog : (& catalog ir.CompilerIrReturnStorageIndex)]
  [callee : i64]
  [expected-c : i64]
  [args : (& args ir.CompilerIrCallArgs)]
  [result : ast.AstType]) : ReturnStorageProof
  (if (> (string.string-length catalog.problem) 0)
    (ReturnStorageProof.Invalid (string.copy catalog.problem))
    (match (names.get catalog.names callee)
      [(names.LookupMissing) (ReturnStorageProof.Unavailable)]
      [(names.LookupFound index)
        (if (or (< index 0) (>= index catalog.len))
          (ReturnStorageProof.Invalid "ambiguous sret callee declaration")
          (let
            [decl : ir.CompilerIrReturnStorageDeclaration
              (ir.compiler-ir-array-shared-view catalog.declarations index)]
            (if (or
              (and (>= expected-c 0) (not (= decl.c-abi? (> expected-c 0))))
              (not
                (match (ir.compiler-ir-global-shared-view decl.signature)
                  [(ast.AstType.CFunc _ mode)
                    (and
                      (= expected-c 2)
                      (match mode
                        [(ast.AstCFunctionMode.NonNull) true]
                        [(ast.AstCFunctionMode.UnsafeNonNull) true]
                        [_ false]))]
                  [_ (not (= expected-c 2))])))
              (ReturnStorageProof.Invalid
                "sret callee uses a different calling convention")
              (match decl.storage
                [(ir.CompilerIrReturnStorage.Some abi)
                  (call-shape bases args result abi)]
                [(ir.CompilerIrReturnStorage.None)
                  (if (or
                    decl.c-abi?
                    (match (& decl.signature)
                      [(ast.AstType.Func _ _) true]
                      [_ false]))
                    ;; A foreign declaration can lack a lowered aggregate
                    ;; contract (for example a variadic signature). Its source
                    ;; result still disproves a forged scalar sret claim.
                    (match (ir.compiler-ir-return-storage-foreign-signature
                      bases
                      decl.signature)
                      [(ast.AstType.Func _ ret-id)
                        (let
                          [ret : ast.AstType
                            (ast.ast-type-segment-bases-get bases ret-id)]
                          (if (ir.compiler-ir-return-storage-type? ret)
                            (ReturnStorageProof.Unavailable)
                            (ReturnStorageProof.Invalid
                              "sret callee does not return an inline aggregate")))]
                      [_
                        (ReturnStorageProof.Invalid
                          "sret callee has a malformed foreign signature")])
                    (ReturnStorageProof.Invalid
                      "sret callee has no return-storage convention"))]))))])))

(define (storage-equal?
  [bases : i64]
  [left : (& left ir.CompilerIrReturnStorage)]
  [right : (& right ir.CompilerIrReturnStorage)]) : bool
  (match left
    [(ir.CompilerIrReturnStorage.None)
      (match right
        [(ir.CompilerIrReturnStorage.None) true]
        [_ false])]
    [(ir.CompilerIrReturnStorage.Some a)
      (match right
        [(ir.CompilerIrReturnStorage.Some b)
          (ir.compiler-ir-return-storage-abi-equal?
            bases
            (& (deref a))
            (& (deref b)))]
        [_ false])]))

(define (function-abi-equal?
  [bases : i64]
  [left : ir.CompilerIrFunctionAbi]
  [right : ir.CompilerIrFunctionAbi]) : bool
  (match left
    [(ir.CompilerIrFunctionAbi.Ordinary)
      (match right
        [(ir.CompilerIrFunctionAbi.Ordinary) true]
        [_ false])]
    [(ir.CompilerIrFunctionAbi.ReturnStorage a)
      (match right
        [(ir.CompilerIrFunctionAbi.ReturnStorage b)
          (ir.compiler-ir-return-storage-abi-equal? bases (deref a) (deref b))]
        [_ false])]
    [(ir.CompilerIrFunctionAbi.SpmdPrivate a)
      (match right
        [(ir.CompilerIrFunctionAbi.SpmdPrivate b)
          (ir.compiler-ir-spmd-private-abi-eq? bases (deref a) (deref b))]
        [_ false])]))

;; Only a canonical non-null CFunc value signature establishes an indirect C
;; calling convention. Consumers must not supply a type manufactured by a raw
;; cast. An erased/unknown function value supplies no storage-reuse proof.
(define (indirect-c
  [bases : i64]
  [catalog : (& catalog ir.CompilerIrReturnStorageIndex)]
  [callee-type : ast.AstType]
  [args : (& args ir.CompilerIrCallArgs)]
  [result : ast.AstType]) : ReturnStorageProof
  (let
    [budget : i64 4096]
    (when
      (> (string.string-length catalog.problem) 0)
      (return
        (ReturnStorageProof.Invalid
          "invalid return-storage declaration catalog")))
    (when (< catalog.type-count 0) (return (ReturnStorageProof.Unavailable)))
    (unless
      (ir.compiler-ir-return-storage-type-valid?
        bases
        catalog.type-count
        (ir.compiler-ir-global-shared-view callee-type)
        (&mut budget)
        64)
      (return
        (ReturnStorageProof.Invalid "invalid indirect sret type identity")))
    (match callee-type
      [(ast.AstType.CFunc signature-id mode)
        (if (match mode
          [(ast.AstCFunctionMode.NonNull) true]
          [(ast.AstCFunctionMode.UnsafeNonNull) true]
          [_ false])
          (let
            [signature : ast.AstType
              (ast.ast-type-segment-bases-get bases signature-id)]
            [found : ReturnStorageProof (ReturnStorageProof.Unavailable)]
            [i : i64 0]
            (match (ir.compiler-ir-global-shared-view signature)
              [(ast.AstType.Func _ result-id)
                (let
                  [source-result : ast.AstType
                    (ast.ast-type-segment-bases-get bases result-id)]
                  (if (not (ir.compiler-ir-return-storage-type? source-result))
                    (ReturnStorageProof.Invalid
                      "indirect sret signature does not return an inline aggregate")
                    (begin
                      (while (< i catalog.len)
                        (let
                          [decl : ir.CompilerIrReturnStorageDeclaration
                            (ir.compiler-ir-array-shared-view
                              catalog.declarations
                              i)]
                          (when
                            (and
                              decl.c-abi?
                              (ast.ast-type-eq-with-seg-bases?
                                bases
                                (ir.compiler-ir-global-shared-view signature)
                                (ir.compiler-ir-return-storage-foreign-signature
                                  bases
                                  decl.signature)))
                            (match decl.storage
                              [(ir.CompilerIrReturnStorage.None) unit]
                              [(ir.CompilerIrReturnStorage.Some abi)
                                (match (ir.compiler-ir-global-shared-view found)
                                  [(ReturnStorageProof.Known previous)
                                    (unless
                                      (ir.compiler-ir-return-storage-abi-equal?
                                        bases
                                        (deref previous)
                                        (deref abi))
                                      (return
                                        (ReturnStorageProof.Invalid
                                          "conflicting indirect sret ABI declarations")))]
                                  [_
                                    (set! found (ReturnStorageProof.Known abi))])]))
                          (set! i (+ i 1))))
                      (match found
                        [(ReturnStorageProof.Known abi)
                          (call-shape bases args result abi)]
                        [_ (ReturnStorageProof.Unavailable)]))))]
              [_
                (ReturnStorageProof.Invalid
                  "indirect sret callee has a malformed CFunc signature")]))
          (ReturnStorageProof.Invalid
            "indirect sret requires a non-null CFunc signature"))]
      [_ (ReturnStorageProof.Unavailable)])))

(defenum CalleeEvidence
  (Unknown)
  (Named i64)
  (ExternalValue i64)
  (Typed ast.AstType))

(define (callee-evidence
  [facts : (& facts StorageFacts)]
  [value : ir.CompilerIrValue]
  [fuel : i64]) : CalleeEvidence
  (if (<= fuel 0)
    (CalleeEvidence.Unknown)
    (match value
      [(ir.CompilerIrValue.Function name) (CalleeEvidence.Named name)]
      [(ir.CompilerIrValue.Global name) (CalleeEvidence.ExternalValue name)]
      [(ir.CompilerIrValue.Var var)
        (if (not (single? facts var))
          (CalleeEvidence.Unknown)
          (let
            [block : i64 (array-ref facts.definition-block var)]
            [position : i64 (array-ref facts.definition-pos var)]
            (if (< block 0)
              (match (ir.compiler-ir-param-seq-ref facts.params position)
                [(ir.CompilerIrParam.Param _ ty _) (CalleeEvidence.Typed ty)])
              (match (ir.compiler-ir-block-seq-ref facts.blocks block)
                [(ir.CompilerIrBlock.Block _ instrs)
                  (match (ir.compiler-ir-instr-seq-ref instrs position)
                    [(ir.CompilerIrInstr.Mov _ source _)
                      (callee-evidence facts source (- fuel 1))]
                    ;; A cast or raw load may produce the right physical bits
                    ;; without preserving a callable declaration contract.
                    [_ (CalleeEvidence.Unknown)])]))))]
      [_ (CalleeEvidence.Unknown)])))

(define (indirect
  [bases : i64]
  [catalog : (& catalog ir.CompilerIrReturnStorageIndex)]
  [facts : (& facts StorageFacts)]
  [value : ir.CompilerIrValue]
  [c? : bool]
  [args : (& args ir.CompilerIrCallArgs)]
  [result : ast.AstType]) : ReturnStorageProof
  (match (callee-evidence facts value 64)
    [(CalleeEvidence.Named name)
      (direct
        bases
        catalog
        name
        (if c?
          1
          0)
        args
        result)]
    [(CalleeEvidence.ExternalValue name)
      (if c?
        (direct bases catalog name 2 args result)
        ;; A language closure stored in an ordinary global has no captured C
        ;; contract. Never infer its environment/callable identity here.
        (ReturnStorageProof.Unavailable))]
    [(CalleeEvidence.Typed ty)
      (if c?
        (match (& ty)
          [(ast.AstType.CFunc _ _) (indirect-c bases catalog ty args result)]
          [_
            (ReturnStorageProof.Invalid
              "indirect C sret callee lacks a CFunc signature")])
        (match ty
          [(ast.AstType.CFunc _ _)
            (ReturnStorageProof.Invalid
              "CFunc sret callee uses the internal calling convention")]
          [_ (ReturnStorageProof.Unavailable)]))]
    [_ (ReturnStorageProof.Unavailable)]))

(define (instruction-contract
  [bases : i64]
  [catalog : (& catalog ir.CompilerIrReturnStorageIndex)]
  [facts : (& facts StorageFacts)]
  [instr : (& instr ir.CompilerIrInstr)]) : ReturnStorageProof
  (if (> (string.string-length catalog.problem) 0)
    (ReturnStorageProof.Invalid "invalid return-storage declaration catalog")
    (let
      [instr : ir.CompilerIrInstr
        (owned_view.compiler-owned-reference-shared-view instr)]
      (match instr
        [(ir.CompilerIrInstr.Call _ name args result)
          (direct bases catalog name -1 args result)]
        [(ir.CompilerIrInstr.CallIndirect (box (fields callee args ty)))
          (indirect bases catalog facts callee false args ty)]
        [(ir.CompilerIrInstr.CallIndirectC (box (fields callee args ty)))
          (indirect bases catalog facts callee true args ty)]
        [_ (ReturnStorageProof.Unavailable)]))))

(define (marked-pointer [instr : (& instr ir.CompilerIrInstr)]) : ir.CompilerIrMaybeValue
  (let
    [instr : ir.CompilerIrInstr
      (owned_view.compiler-owned-reference-shared-view instr)]
    [args : ir.CompilerIrCallArgs
      (match instr
        [(ir.CompilerIrInstr.Call _ _ args _) args]
        [(ir.CompilerIrInstr.CallIndirect (box (fields args))) args]
        [(ir.CompilerIrInstr.CallIndirectC (box (fields args))) args]
        [_ (ir.CompilerIrCallArgs.Nil)])]
    (match args
      [(ir.CompilerIrCallArgs.Sret values index)
        (if (and (>= index 0) (< index (array-length values)))
          (ir.CompilerIrMaybeValue.Some
            (ir.compiler-ir-array-shared-view values index))
          (ir.CompilerIrMaybeValue.No))]
      [_ (ir.CompilerIrMaybeValue.No)])))

(define (instruction-proof-with-globals
  [bases : i64]
  [catalog : (& catalog ir.CompilerIrReturnStorageIndex)]
  [facts : (& facts StorageFacts)]
  [globals : (& globals GlobalCells)]
  [instr : (& instr ir.CompilerIrInstr)]) : ReturnStorageProof
  (match (marked-pointer instr)
    [(ir.CompilerIrMaybeValue.No) (ReturnStorageProof.Unavailable)]
    [(ir.CompilerIrMaybeValue.Some pointer)
      (let
        [budget : i64 256]
        [storage : StorageRange
          (range-with-globals facts globals pointer (&mut budget))]
        (match storage
          [(StorageRange.Unproven) (ReturnStorageProof.Unavailable)]
          [(StorageRange.Unknown)
            (if (<= budget 0)
              (ReturnStorageProof.Unavailable)
              (ReturnStorageProof.Invalid
                "sret argument is not a proven inline output range"))]
          [(StorageRange.GlobalCell bytes align)
            (match (instruction-contract bases catalog facts instr)
              [(ReturnStorageProof.Known boxed)
                (cond
                  [(< bytes (deref boxed).bytes)
                    (ReturnStorageProof.Invalid
                      "sret inline global cell is smaller than callee ABI")]
                  [(< align (deref boxed).alignment)
                    (ReturnStorageProof.Invalid
                      "sret inline global cell alignment is smaller than callee ABI")]
                  [else (ReturnStorageProof.Known boxed)])]
              [(ReturnStorageProof.Invalid message)
                (ReturnStorageProof.Invalid message)]
              [(ReturnStorageProof.Unavailable)
                (ReturnStorageProof.Unavailable)])]
          [(StorageRange.Range root bytes)
            (match (instruction-contract bases catalog facts instr)
              [(ReturnStorageProof.Known boxed)
                (let
                  [abi : ir.CompilerIrReturnStorageAbi
                    (ir.compiler-ir-box-shared-view boxed)]
                  (cond
                    [(not (range-output? facts root abi.output))
                      (ReturnStorageProof.Invalid
                        "sret allocation type differs from callee output")]
                    [(< bytes abi.bytes)
                      (ReturnStorageProof.Invalid
                        "sret output range is smaller than callee ABI")]
                    [(> abi.alignment 8) (ReturnStorageProof.Unavailable)]
                    [else (ReturnStorageProof.Known boxed)]))]
              [(ReturnStorageProof.Invalid message)
                (ReturnStorageProof.Invalid message)]
              [(ReturnStorageProof.Unavailable)
                (ReturnStorageProof.Unavailable)])]))]))

(define (instruction-proof
  [bases : i64]
  [catalog : (& catalog ir.CompilerIrReturnStorageIndex)]
  [facts : (& facts StorageFacts)]
  [instr : (& instr ir.CompilerIrInstr)]) : ReturnStorageProof
  (let
    [empty : GlobalCells (global-cells-none)]
    (instruction-proof-with-globals bases catalog facts (& empty) instr)))