;; The counted-loop unroller's remainder runs exactly the trips the unrolled
;; groups leave: none when the trip count is a multiple of the factor, so the
;; group's fall-out leaves straight for the loop exit through the zero-trip
;; check (src/compiler_optimize.tl, the remainder note above
;; `opt-unroll-apply`). Each loop below is run at every trip count from 0 to
;; 70 -- zero, one, odd and even counts, exact multiples of 2, 4 and 16 and one
;; either side of them -- and both what it writes and the values read after
;; it (the counter and the carried state) are checked against an independent
;; reference.
;;
;; The shapes are the ladder's: a load-and-store copy (K=2), an arithmetic
;; recurrence (K=16 with the K=4 cascade), a reduction (private partial sums),
;; and a descending overlapping shift (UNR-2).
(import stdlib.iterator)

;; K=2 load-and-store class.
(define (urt-copy
  [dst : (&mut dst (__tl_dyn-array i64))]
  [src : (& src (__tl_dyn-array i64))]
  [n : i64]) : i64
  (let
    [i : i64 0]
    (while (< i n)
      (set! (array-ref dst i) (array-ref src i))
      (set! i (+ i 1)))
    i))

;; Store-free recurrence: K=16 with the cascade; both the state and the counter
;; are read after the loop.
(define (urt-hash [n : i64] [seed : i64]) : i64
  (let
    [acc : i64 seed]
    [i : i64 0]
    (while (< i n)
      (set! acc (+ (* acc 31) (bit-xor i 7)))
      (set! i (+ i 1)))
    (+ (* acc 3) i)))

;; A reduction from a nonzero start: private partial sums joined on exit.
(define (urt-sum [src : (& src (__tl_dyn-array i64))] [from : i64] [n : i64]) : i64
  (let
    [acc : i64 0]
    [i : i64 from]
    (while (< i n)
      (set! acc (+ acc (array-ref src i)))
      (set! i (+ i 1)))
    (+ acc (* i 1000))))

;; Descending overlapping shift by one slot.
(define (urt-shift [buf : (&mut buf (__tl_dyn-array i64))] [n : i64]) : i64
  (let
    [i : i64 (- n 1)]
    (while (>= i 0)
      (set! (array-ref buf (+ i 1)) (array-ref buf i))
      (set! i (- i 1)))
    i))

(define (urt-value [k : i64]) : i64
  (+ (* k 7919) 3))

;; Zero when every shape agrees with its reference at trip count N; otherwise a
;; code naming the first that did not, which becomes the exit status.
(define (urt-check
  [src : (& src (__tl_dyn-array i64))]
  [dst : (&mut dst (__tl_dyn-array i64))]
  [n : i64]
  [hash-expected : i64]) : i64
  (let
    [sentinel : i64 (- 0 77)]
    [failure : i64 0]
    (for [k (iterator.range 0 (array-length dst))]
      (set! (array-ref dst k) sentinel))
    (when (!= (urt-copy dst src n) n) (set! failure 1))
    (for [k (iterator.range 0 (array-length dst))]
      (when
        (and
          (= failure 0)
          (!=
            (array-ref dst k)
            (if (< k n)
              (urt-value k)
              sentinel)))
        (set! failure 2)))
    (when
      (and (= failure 0) (!= (urt-hash n 5) (+ (* hash-expected 3) n)))
      (set! failure 3))
    (let
      [from : i64 3]
      [last : i64
        (if (< n from)
          from
          n)]
      ;; sum of urt-value over [from, n), and the counter's exit value
      [expected : i64 0]
      (for [k (iterator.range from n)]
        (+= expected (urt-value k)))
      (when
        (and (= failure 0) (!= (urt-sum src from n) (+ expected (* last 1000))))
        (set! failure 4)))
    (for [k (iterator.range 0 (array-length dst))]
      (set! (array-ref dst k) (urt-value k)))
    (when (and (= failure 0) (!= (urt-shift dst n) (- 0 1))) (set! failure 5))
    (for [k (iterator.range 0 (array-length dst))]
      (let
        [want : i64
          (cond
            [(= k 0) (urt-value 0)]
            [(<= k n) (urt-value (- k 1))]
            [else (urt-value k)])]
        (when (and (= failure 0) (!= (array-ref dst k) want)) (set! failure 6))))
    failure))

(define (main) : i64
  (let
    [limit : i64 70]
    [src : (__tl_dyn-array i64) (__tl_make-array i64 (+ limit 2))]
    [dst : (__tl_dyn-array i64) (__tl_make-array i64 (+ limit 2))]
    [hash-expected : i64 5]
    [result : i64 42]
    (for [k (iterator.range 0 (+ limit 2))]
      (set! (array-ref src k) (urt-value k)))
    (for [n (iterator.range 0 (+ limit 1))]
      (let
        [failure : i64 (urt-check (& src) (&mut dst) n hash-expected)]
        (when (and (= result 42) (!= failure 0)) (set! result failure)))
      ;; The recurrence one trip further, one step per outer trip.
      (set! hash-expected (+ (* hash-expected 31) (bit-xor n 7))))
    result))