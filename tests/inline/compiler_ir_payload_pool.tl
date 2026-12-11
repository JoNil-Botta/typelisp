;; IR payloads live in the list store of the type pool the reader selects
;; (#11509): their ids resolve there and in its retained clone, and a view of one
;; stays readable while the pool lives.
(import compiler_ast_types as ast)
(import compiler_ir_types as ir)
(import stdlib.iterator)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.test)

(define (long-text [index : i64]) : String
  (let
    [text : String (str_cat.str-cat "payload " (string.int->string index))]
    (for [_ (iterator.range 0 8)]
      (set! text (str_cat.str-cat (string.copy (& text)) text)))
    text))

(test
  ir-payload-view-outlives-store-growth
  (let
    [first : i64 (ir.compiler-ir-payload (& (long-text 0)))]
    [view : String (ir.compiler-ir-payload-text first)]
    [empty : i64 (ir.compiler-ir-payload "")]
    (for [index (iterator.range 1 200)]
      (ir.compiler-ir-payload (& (long-text index))))
    (test.assert-true (string.eq (& view) (& (long-text 0))) "old view")
    (for [index (iterator.range 0 200)]
      (let
        [text : String (long-text index)]
        [id : i64 (ir.compiler-ir-payload (& text))]
        (when
          (= index 0)
          (test.assert-i64-eq id first "equal bytes share an id"))
        (test.assert-true
          (string.eq (& (ir.compiler-ir-payload-text id)) (& text))
          "payload text after growth")))
    (test.assert-i64-eq (ir.compiler-ir-payload-length empty) 0 "empty length")
    (test.assert-true
      (string.eq (& (ir.compiler-ir-payload-text empty)) "")
      "empty text")))

;; The driver copies a lowered program's types into a retained pool and retires
;; the source; the optimizer and backend then read the program's ids there.
(test
  ir-payload-ids-hold-in-retained-clone
  (let
    [source : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 4 16)]
    [_select : unit (ast.ast-node-pool-reader-use! source)]
    [ids : (__tl_dyn-array i64) (__tl_make-array i64 8)]
    (for [index (iterator.range 0 8)]
      (set!
        (array-ref ids index)
        (ir.compiler-ir-payload (& (long-text index)))))
    (let
      [retained : ast.AstNodePoolContext
        (ast.ast-node-pool-context-clone-types-only source)]
      (ast.ast-node-pool-reader-use! retained)
      (ir.compiler-ir-payload "only in the clone")
      (for [index (iterator.range 0 8)]
        (test.assert-true
          (string.eq
            (& (ir.compiler-ir-payload-text (array-ref ids index)))
            (& (long-text index)))
          "payload text in the clone")
        (test.assert-i64-eq
          (ir.compiler-ir-payload (& (long-text index)))
          (array-ref ids index)
          "the clone re-finds the id"))
      (ast.ast-node-pool-reader-clear!))))