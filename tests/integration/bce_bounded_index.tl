;; bce_bounded_index.tl - bounds checks removed from loops whose index is not
;; a counter, and the traps that must survive when the index can reach the
;; length.
;;
;; `sift-down` reads `heap[2*i + 1]` and `heap[2*i + 2]` under `< n` and moves
;; `i` to the smaller child; its guard states `n <= heap.len`, `start < n` and
;; the shift's wrap fence. `lower-bound` is a `lo < hi` binary search whose
;; high end becomes the midpoint itself, read at `keys[base + mid]`.
;;
;;   arg 1  size of both arrays
;;   arg 2  mode
;;     0  in range. Exit 42, the checksum on stdout.
;;     1  `n` for the sift is size + 9: the guard fails, the root sinks past
;;        the end of the heap and the checked loop aborts on the child read.
;;     2  `n` for the search is size + 1: the guard fails and the checked
;;        search aborts on the midpoint that reaches the length.
;;     3  `lower-bound-wide` sets `hi = mid + extra`, which is no strict
;;        interval: with size 10, extra 6 and key 17 the midpoint reaches 12
;;        and every opt level aborts on it.
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector i64 core) as i64vec)

(define (sift-down [heap : (&mut heap (Slice i64))] [n : i64] [start : i64]) : unit
  (let
    [idx : i64 start]
    [item : i64 (array-ref heap idx)]
    (while true
      (let
        [left : i64 (+ (shl idx 1) 1)]
        (when (>= left n) (break))
        (let
          [best : i64 left]
          [right : i64 (+ left 1)]
          (when
            (and (< right n) (< (array-ref heap right) (array-ref heap left)))
            (set! best right))
          (if (< (array-ref heap best) item)
            (begin
              (set! (array-ref heap idx) (array-ref heap best))
              (set! idx best))
            (break)))))
    (set! (array-ref heap idx) item)))

(define (lower-bound
  [keys : (& keys (Slice i64))]
  [base : i64]
  [n : i64]
  [key : i64]) : i64
  (let
    [lo : i64 0]
    [hi : i64 n]
    (while (< lo hi)
      (let
        [mid : i64 (shr (+ lo hi) 1)]
        (if (< (array-ref keys (+ base mid)) key)
          (set! lo (+ mid 1))
          (set! hi mid))))
    lo))

(define (main) : i64
  (let
    [size : i64 (string.>int (io.arg 1))]
    [mode : i64 (string.>int (io.arg 2))]
    [heap-v : i64vec.Vec (i64vec.with-capacity size)]
    [keys-v : i64vec.Vec (i64vec.with-capacity size)]
    [i : i64 0]
    [acc : i64 0]
    (while (< i size)
      (i64vec.push! heap-v (* i 3))
      (i64vec.push! keys-v (* i 2))
      (set! i (+ i 1)))
    (let
      [heap : (&mut heap-v (Slice i64)) (i64vec.view-mut (&mut heap-v))]
      (set! (array-ref heap 0) 1000000)
      (sift-down
        heap
        (if (= mode 1)
          (+ size 9)
          size)
        0)
      (set! i 0)
      (while (< i size)
        (set! acc (+ (* acc 31) (array-ref heap i)))
        (set! i (+ i 1))))
    (let
      [keys : (& keys-v (Slice i64)) (i64vec.view (& keys-v))]
      [n : i64
        (if (= mode 2)
          (+ size 1)
          size)]
      [k : i64 0]
      (while (< k 8)
        (set! acc (+ (* acc 7) (lower-bound keys 0 n (* k 9))))
        (set! k (+ k 1)))
      (set! acc (+ (* acc 7) (lower-bound keys 0 n (* size 4))))
      (when (= mode 3) (set! acc (+ acc (lower-bound-wide keys size 6 17)))))
    (io.println "{}" acc)
    42))

(define (lower-bound-wide
  [keys : (& keys (Slice i64))]
  [n : i64]
  [extra : i64]
  [key : i64]) : i64
  (let
    [lo : i64 0]
    [hi : i64 n]
    (while (< lo hi)
      (let
        [mid : i64 (shr (+ lo hi) 1)]
        (if (< (array-ref keys mid) key)
          (set! lo (+ mid 1))
          (set! hi (+ mid extra)))))
    lo))