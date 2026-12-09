;; Bind GNU SFrame v3 function descriptors to their physical input code and
;; merge the live ones. The bounded codec in compiler_sframe_v3.tl validates
;; every header, index, attribute and frame row before this adapter sees a
;; table; this layer only pairs each function-start field with its
;; R_X86_64_PC64 relocation, keeps one GC record per function and orders the
;; survivors. An edge runs from live code to its descriptor and rows, never
;; back, so SFrame cannot keep otherwise-dead code.
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import compiler_sframe_v3 as sf)
(import stdlib.iterator)
(import stdlib.vector)
(import stdlib.sort)
(import (vector.vector i64) as keys)
(import (sort.vec i64) as key_sort)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)

;; One live descriptor: its decoded image and function, and its start in the
;; caller's code coordinates.
(defstruct Selection
  (image i64)
  (function i64)
  (start i64))

(defenum ResultImage
  (Ok sf.CompilerSframeV3Image)
  (Err String))

(define (function-error [reason : (& str)] [function : i64]) : String
  (cat.str-cat
    "sframe: "
    reason
    " (function "
    (string.int->string function)
    ")"))

(define (codec-error [error : (& sf.CompilerSframeV3Error)]) : String
  (cat.str-cat
    (string.copy (& error.message))
    " at byte "
    (string.int->string error.byte-offset)))

(define (empty-image) : sf.CompilerSframeV3Image
  (sf.CompilerSframeV3Image
    0
    0
    true
    true
    (__tl_make-array sf.CompilerSframeV3Function 0)
    (__tl_make-array sf.CompilerSframeV3Row 0)))

;; The decoder emits functions in physical index order; RELAs may be permuted.
(define (find-function [image : (& sf.CompilerSframeV3Image)] [offset : i64]) : i64
  (let
    [lo : i64 0]
    [hi : i64 (array-length image.functions)]
    (while (< lo hi)
      (let
        [mid : i64 (/ (+ lo hi) 2)]
        (if (< (array-ref image.functions mid).index-byte-offset offset)
          (set! lo (+ mid 1))
          (set! hi mid))))
    (if (and
      (< lo (array-length image.functions))
      (= (array-ref image.functions lo).index-byte-offset offset))
      lo
      -1)))

;; Decode one input `.sframe`, check that each function start has exactly one
;; relocation into its code owner, and add a GC record per function retained
;; only by that owner. The input adapter already checked the relocation kind
;; and that its target is defined code.
(define (defer! [g : (&mut g graph.Graph)] [section : i64]) : graph.Status
  (let
    [limits : sf.CompilerSframeV3Limits (sf.compiler-sframe-v3-default-limits)]
    [policy : sf.CompilerSframeV3Policy (sf.compiler-sframe-v3-policy)]
    (match (sf.compiler-sframe-v3-decode-with-policy
      (& (array-ref g.sections.slots section).bytes)
      0
      (& policy)
      (& limits))
      [(Err error) (Err (codec-error (& error)))]
      [(Ok image)
        (unless
          image.decoded-field-pcrel?
          (return
            (Err
              "sframe: relocatable function starts must be field-PC-relative")))
        (let
          [count : i64 (array-length image.functions)]
          [seen : (__tl_dyn-array bool) (__tl_make-array bool count)]
          [found : i64 0]
          [records : i64 (gc.count (& g.gc))]
          [edge : i64 (array-ref g.sections.slots section).first-edge]
          (for [i (iterator.range 0 count)]
            (gc.add-node! (&mut g.gc) gc.record section))
          (while (>= edge 0)
            (let
              [r : graph.LinkEdge (array-ref g.edges.slots edge)]
              [id : i64 (find-function (& image) r.offset)]
              (when
                (< id 0)
                (return
                  (Err "sframe: relocation outside a function start field")))
              (when
                (array-ref seen id)
                (return
                  (Err
                    (function-error "duplicate function start relocation" id))))
              (set! (array-ref seen id) true)
              (+= found 1)
              (let
                [size : i64 (array-ref image.functions id).size]
                [sym : (& g graph.LinkSymbol)
                  (& (array-ref g.symbols.slots r.symbol))]
                [owner : i64 sym.section]
                (unless
                  (= (array-ref image.functions id).raw-start-addend 0)
                  (return
                    (Err (function-error "nonzero in-place function start" id))))
                (unless
                  (and
                    (>= owner 0)
                    (>= r.addend (- 0 sym.value))
                    (<=
                      r.addend
                      (-
                        (- (array-ref g.sections.slots owner).size sym.value)
                        size)))
                  (return
                    (Err
                      (function-error "function range outside code owner" id))))
                (try
                  (graph.gc-status
                    (gc.add-edge!
                      (&mut g.gc)
                      (graph.node g owner)
                      (+ records id)
                      (gc.UnwindFde)))))
              (set! edge r.next)))
          (unless
            (= found count)
            (return (Err "sframe: missing function start relocation")))
          (graph.defer-associated!
            g
            graph.per-record-owner
            section
            records
            (graph.keep-sframe-image! g image)))])))

;; Merge the selected descriptors into one image sorted by start, the input
;; order of `selected` breaking ties. Live functions must not share a start
;; or overlap, and every contributing table must agree on the fixed offsets.
(define (merge
  [images : (& im (__tl_dyn-array sf.CompilerSframeV3Image))]
  [selected : (& (__tl_dyn-array Selection))]) : ResultImage
  (let
    [count : i64 (array-length selected)]
    [order : keys.Vec (keys.new)]
    [row-count : i64 0]
    (when (= count 0) (return (Ok (empty-image))))
    (for [i (iterator.range 0 count)]
      (let
        [s : Selection (array-ref selected i)]
        (unless
          (and (>= s.start 0) (< s.start 2147483648))
          (return
            (Err (function-error "start outside the code range" s.function))))
        (+=
          row-count
          (array-ref (array-ref images s.image).functions s.function).row-count)
        (keys.push-ref! (&mut order) (+ (* s.start 4294967296) i))))
    (key_sort.sort! (&mut order))
    (let
      [first : i64 (array-ref selected 0).image]
      [out : sf.CompilerSframeV3Image
        (sf.CompilerSframeV3Image
          (array-ref images first).fixed-fp-offset
          (array-ref images first).fixed-ra-offset
          true
          true
          (__tl_make-array sf.CompilerSframeV3Function count)
          (__tl_make-array sf.CompilerSframeV3Row row-count))]
      [rows : i64 0]
      [previous-end : i64 -1]
      (for [k (iterator.range 0 count)]
        (let
          [s : Selection
            (array-ref selected (% (array-ref order.slots k) 4294967296))]
          [image : (& im sf.CompilerSframeV3Image)
            (& (array-ref images s.image))]
          [f : sf.CompilerSframeV3Function
            (array-ref image.functions s.function)]
          (unless
            (and
              (= image.fixed-fp-offset out.fixed-fp-offset)
              (= image.fixed-ra-offset out.fixed-ra-offset))
            (return (Err "sframe: inputs disagree on fixed FP or RA offsets")))
          (when
            (< s.start previous-end)
            (return
              (Err
                (function-error
                  "live function overlaps its predecessor"
                  s.function))))
          (set! previous-end (+ s.start f.size))
          (for [j (iterator.range 0 f.row-count)]
            (set!
              (array-ref out.rows (+ rows j))
              (array-ref image.rows (+ f.row-start j))))
          (set! f.start-address s.start)
          (set! f.index-byte-offset 0)
          (set! f.raw-start-addend 0)
          (set! f.row-start rows)
          (+= rows f.row-count)
          (set! (array-ref out.functions k) f)))
      (Ok out))))