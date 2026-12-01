(import stdlib.format)
(import stdlib.string)

(defmacro (generated-owner [T : type]) : Module
  `(begin
    (module generated.format_debug_layer)
    (import stdlib.format)
    (defstruct Layer
      (value ,T))
    (define (debug
      [layer : (& Layer)]
      [sink : (&mut sink format.Formatter)]
      [context : format.DebugContext]) : format.FormatResult
      (format.debug-child! sink context layer.value)
      (format.formatter-result sink))))

(import (generated-owner i64) as generated)

(defstruct Depth
  (edges i64)
  (role i64))

(defstruct Leaf
  (value i64))

(define leaf-calls : i64
  0)
(define projections : i64
  0)

(define (project) : Leaf
  (+= projections 1)
  (Leaf 7))

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-Leaf
  [leaf : (& Leaf)]
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (+= leaf-calls 1)
  (format.debug-render-resolved! i64 leaf.value sink context)
  (format.formatter-result sink))

;; Conforming manual recursion consumes the context of each child.
;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-Depth
  [node : (& Depth)]
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (if (> node.edges 0)
    (begin
      (format.debug-child! sink context (Depth (- node.edges 1) node.role))
      (format.formatter-result sink))
    (match node.role
      [0
        (format.debug-render-resolved! i64 7 sink context)
        (format.formatter-result sink)]
      [1
        (let
          [builder (format.debug-list sink context)]
          (format.debug-list-entry! (&mut builder) (project))
          (format.debug-list-finish builder))]
      [2
        (let
          [builder (format.debug-tuple sink context)]
          (format.debug-tuple-entry! (&mut builder) (project))
          (format.debug-tuple-finish builder))]
      [3
        (let
          [builder (format.debug-struct sink context "D")]
          (format.debug-struct-field! (&mut builder) "v" (project))
          (format.debug-struct-finish builder))]
      [4
        (let
          [builder (format.debug-map sink context)]
          (format.debug-map-entry! (&mut builder) (project) (project))
          (format.debug-map-finish builder))]
      [5
        (let
          [builder (format.debug-set sink context)]
          (format.debug-set-entry! (&mut builder) (project))
          (format.debug-set-finish builder))]
      [6
        (let
          [items (array (Leaf 7))]
          (format.debug-child! sink context (array-ref items 8))
          (format.formatter-result sink))]
      [7
        (let
          [borrowed (Leaf 7)]
          (format.debug-render-resolved!
            (& borrowed Leaf)
            (& borrowed)
            sink
            context)
          (format.formatter-result sink))]
      [8
        (format.debug-render-resolved! (Box Leaf) (box (project)) sink context)
        (format.formatter-result sink)]
      [10
        (format.debug-render-resolved!
          generated.Layer
          (generated.Layer 7)
          sink
          context)
        (format.formatter-result sink)]
      [_
        ;; A hook can deliberately start a new formatting root.
        (format.formatter-write-string! sink (format.format "{:?}" (Depth 1 0)))
        (format.formatter-result sink)])))

(define (main) : i64
  (let
    [level-64 (Depth 64 0)]
    [reference (& level-64)]
    [retained (format.args "{:?}" level-64)]
    [retained-temporary (format.args "{:?}" (Depth 64 0))]
    [retained-reference (format.args "{:?}" reference)]
    [retained-named (format.args "{node:?}" (format.named node level-64))]
    (if (and
      (string.eq (format.format "{:?}" (Depth 0 0)) "7")
      (string.eq (format.format "{:?}" (Depth 1 0)) "7")
      (string.eq (format.format "{:?}" (Depth 63 0)) "7")
      (string.eq (format.format "{:?}" level-64) "7")
      (string.eq (format.format "{:?}" reference) "...")
      (string.eq (format.format retained) "7")
      (string.eq (format.format retained-temporary) "7")
      (string.eq (format.format retained-reference) "...")
      (string.eq (format.format retained-named) "7")
      (string.eq (format.format "{:?}" (Depth 65 0)) "...")
      (string.eq (format.format "{:?}" (Depth 63 1)) "[7]")
      (= leaf-calls 1)
      (= projections 1)
      (string.eq (format.format "{:?}" (Depth 64 1)) "[...]")
      (string.eq (format.format "{:?}" (Depth 64 2)) "(...,)")
      (string.eq (format.format "{:?}" (Depth 64 3)) "D { v: ... }")
      (string.eq (format.format "{:?}" (Depth 64 4)) "{...: ...}")
      (string.eq (format.format "{:?}" (Depth 64 5)) "{...}")
      (string.eq (format.format "{:?}" (Depth 64 6)) "...")
      (string.eq (format.format "{:?}" (Depth 64 7)) "...")
      (string.eq (format.format "{:?}" (Depth 64 8)) "...")
      (string.eq (format.format "{:?}" (Depth 64 9)) "7")
      (string.eq (format.format "{:?}" (Depth 63 10)) "7")
      (string.eq (format.format "{:?}" (Depth 64 10)) "...")
      (string.eq (format.format "{:X?}" (box (cast 42 : i64))) "2A")
      (= leaf-calls 1)
      (= projections 1))
      42
      1)))