;# Byte ordering for history-independent Debug of unordered generated
;# collections.
;#
;# `hashmap.Map` and `set.Set` store entries in open-addressed bucket order,
;# which depends on capacity and on insertion/removal history.
;# `stdlib.format.debug-unordered!` renders every logical key/value once into an
;# owned fragment and emits the fragments ordered by this module's
;# `record-order` (map entries by key bytes, then value bytes), so equal logical
;# contents print identically regardless of history or capacity. Only dense i64
;# indices are sorted, by a three-way byte compare per field; fragments are
;# compared through shared borrows and are never cloned. This module is
;# format-free; a generated collection module imports it only when
;# `stdlib.format` is loaded, so a program that never formats loads it never.
(import stdlib.string)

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