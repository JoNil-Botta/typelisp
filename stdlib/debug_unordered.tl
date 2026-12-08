;# History-independent Debug for unordered generated collections.
;#
;# `hashmap.Map` and `set.Set` store entries in open-addressed bucket order,
;# which depends on capacity and on insertion/removal history. Their Debug
;# owner hooks therefore render every logical key/value once into an owned
;# fragment, using exactly the child context a `DebugMap`/`DebugSet` entry
;# would receive, and then emit the fragments ordered by their final rendered
;# bytes (map entries by key bytes, then value bytes). Equal logical contents
;# print identically regardless of history or capacity. The order is computed
;# per formatting mode, so `{:#?}` and `{:x?}` order by their own bytes.
;#
;# Only dense i64 indices are sorted, by a three-way byte compare per field;
;# fragments are compared through shared borrows and are never cloned. Each
;# child hook runs exactly once; its relative invocation order across entries
;# is unspecified. The first explicit child-hook error stops the scan and is
;# returned; final-sink failures follow the canonical emission order.
;#
;# The owner hooks are emitted by `stdlib.debug_unordered_hook.debug-hook`,
;# which imports this module into a generated collection only when it emits a
;# hook, so a program that never loads `stdlib.format` never loads this module.
;# Emitted code names its runtime helpers through the `debug_unordered` alias.
;# The comptime-only `fragment!` macros live in the hook module, which is loaded
;# with hashmap/set, so they keep their native embedded-catalog route.
(import stdlib.format)
(import stdlib.string)

;: Context a builder entry passes to its children: one more indentation level.
(define (entry-context [context : format.DebugContext]) : format.DebugContext
  (format.DebugContext
    context.options
    context.remaining-depth
    (+ context.indentation 1)
    context.width-present))

;: Move the scratch Formatter's first error into `status` and clear it, so the
;: String sink never treats a child-hook error as its own failure.
(define (take-status!
  [formatter : (&mut formatter format.Formatter)]
  [status : (&mut status i64)]) : String
  (when
    (!= formatter.status 0)
    (when (= (deref status) 0) (set! (deref status) formatter.status))
    (set! formatter.status 0))
  "")

;: Compare `left` and `right` by bytes: -1, 0, or 1. A prefix sorts first.
(define (compare-bytes [left : (& left str)] [right : (& right str)]) : i64
  (let
    [left-len : i64 (string-length left)]
    [right-len : i64 (string-length right)]
    [limit : i64
      (if (< left-len right-len)
        left-len
        right-len)]
    [idx : i64 0]
    [order : i64 0]
    (while (and (= order 0) (< idx limit))
      (let
        [lc : i64 (cast (string-ref left idx) : i64)]
        [rc : i64 (cast (string-ref right idx) : i64)]
        (if (= lc rc)
          (set! idx (+ idx 1))
          (set!
            order
            (if (< lc rc)
              -1
              1)))))
    (cond
      [(!= order 0) order]
      [(< left-len right-len) -1]
      [(> left-len right-len) 1]
      [else 0])))

;: Whether record `left` sorts before record `right`. A record is `stride`
;: consecutive fragments compared in order by their rendered bytes.
(define (record-less?
  [fragments : (& fragments (__tl_dyn-array String))]
  [stride : i64]
  [left : i64]
  [right : i64]) : bool
  (let
    [field : i64 0]
    [order : i64 0]
    (while (and (= order 0) (< field stride))
      (set!
        order
        (compare-bytes
          (& (array-ref fragments (+ (* left stride) field)))
          (& (array-ref fragments (+ (* right stride) field)))))
      (set! field (+ field 1)))
    (< order 0)))

;: Stable ascending order of `count` records, as record indices. Runs of 16
;: use insertion sort; longer inputs merge bottom-up with O(n) i64 scratch.
(define (record-order
  [fragments : (& fragments (__tl_dyn-array String))]
  [stride : i64]
  [count : i64]) : (__tl_dyn-array i64)
  (let
    [order : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [i : i64 0]
    [chunk-start : i64 0]
    (while (< i count)
      (set! (array-ref order i) i)
      (set! i (+ i 1)))
    (while (< chunk-start count)
      (let
        [chunk-end : i64
          (if (> 16 (- count chunk-start))
            count
            (+ chunk-start 16))]
        [next : i64 (+ chunk-start 1)]
        (while (< next chunk-end)
          (let
            [value : i64 (array-ref order next)]
            [j : i64 next]
            (while (if (> j chunk-start)
              (record-less? fragments stride value (array-ref order (- j 1)))
              false)
              (set! (array-ref order j) (array-ref order (- j 1)))
              (set! j (- j 1)))
            (set! (array-ref order j) value)
            (set! next (+ next 1))))
        (set! chunk-start chunk-end)))
    (when
      (> count 16)
      (let
        [scratch : (__tl_dyn-array i64) (__tl_make-array i64 count)]
        [width : i64 16]
        (while (< width count)
          (let
            [left : i64 0]
            (while (< left count)
              (let
                [mid : i64
                  (if (> width (- count left))
                    count
                    (+ left width))]
                [right : i64
                  (if (> width (- count mid))
                    count
                    (+ mid width))]
                [left-index : i64 left]
                [right-index : i64 mid]
                [out : i64 left]
                (while (< out right)
                  (if (if (< left-index mid)
                    (if (< right-index right)
                      (not
                        (record-less?
                          fragments
                          stride
                          (array-ref order right-index)
                          (array-ref order left-index)))
                      true)
                    false)
                    (begin
                      (set!
                        (array-ref scratch out)
                        (array-ref order left-index))
                      (set! left-index (+ left-index 1)))
                    (begin
                      (set!
                        (array-ref scratch out)
                        (array-ref order right-index))
                      (set! right-index (+ right-index 1))))
                  (set! out (+ out 1)))
                (set! out left)
                (while (< out right)
                  (set! (array-ref order out) (array-ref scratch out))
                  (set! out (+ out 1)))
                (set! left right)))
            (set! width (* width 2))))))
    order))

;: Write one pre-rendered entry with the builder's punctuation and layout.
;: A nonempty `key` is a map key followed by `": "`; set entries pass "".
(define (emit-entry!
  [state : (&mut builder (format.DebugBuilderState sink))]
  [key : String]
  [value : String]) : unit
  (format.debug-builder-before! state)
  (when
    (> (string.string-length (& key)) 0)
    (format.formatter-write-string! state.formatter key)
    (format.formatter-write-string! state.formatter ": "))
  (format.formatter-write-string! state.formatter value)
  (format.debug-builder-after! state))

;: Report the first child-hook error without writing any collection output.
(define (scan-failed [sink : (&mut sink format.Formatter)] [status : i64]) : format.FormatResult
  (format.debug-note-result! sink (FormatErr status))
  (FormatErr status))

;: Emit `count` rendered key/value records as a map in canonical order.
(define (finish-map!
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]
  [fragments : (__tl_dyn-array String)]
  [count : i64]
  [status : i64]) : format.FormatResult
  (if (!= status 0)
    (scan-failed sink status)
    (let
      [order : (__tl_dyn-array i64) (record-order (& fragments) 2 count)]
      [builder (format.debug-map sink context)]
      [i : i64 0]
      (while (< i count)
        (let
          [record : i64 (array-ref order i)]
          (emit-entry!
            (format.debug-map-state (&mut builder))
            (replace! (array-ref fragments (* record 2)) "")
            (replace! (array-ref fragments (+ (* record 2) 1)) "")))
        (set! i (+ i 1)))
      (format.debug-map-finish builder))))

;: Emit `count` rendered values as a set in canonical order.
(define (finish-set!
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]
  [fragments : (__tl_dyn-array String)]
  [count : i64]
  [status : i64]) : format.FormatResult
  (if (!= status 0)
    (scan-failed sink status)
    (let
      [order : (__tl_dyn-array i64) (record-order (& fragments) 1 count)]
      [builder (format.debug-set sink context)]
      [i : i64 0]
      (while (< i count)
        (emit-entry!
          (format.debug-set-state (&mut builder))
          ""
          (replace! (array-ref fragments (array-ref order i)) ""))
        (set! i (+ i 1)))
      (format.debug-set-finish builder))))