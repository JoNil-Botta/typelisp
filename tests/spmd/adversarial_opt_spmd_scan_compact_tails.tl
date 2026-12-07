;; #7063 red-team control (same result in every --backend-mode): An i16 spmd-scan and spmd-compact over shrinking ranges are exact for every head and tail.
(define (sc
  [xs : (& xs (__tl_dyn-array i16))]
  [out : (&mut out (__tl_dyn-array i64))]
  [s : i64]
  [e : i64]) : unit
  (spmd-scan
    sum
    ([i : i64 s e] [prefix : i64 0])
    (cast (array-ref xs i) : i64)
    (set! (array-ref out i) prefix)))

(define (cp
  [xs : (& xs (__tl_dyn-array i16))]
  [out : (&mut out (__tl_dyn-array i64))]
  [s : i64]
  [e : i64]) : i64
  (spmd-compact
    ([i : i64 s e] [slot : i64 0])
    (> (array-ref xs i) (cast 0 : i16))
    (set! (array-ref out slot) (cast (array-ref xs i) : i64))))

(define (main) : i64
  (let
    [xs : (__tl_dyn-array i16) (__tl_make-array i16 70)]
    [out : (__tl_dyn-array i64) (__tl_make-array i64 70)]
    [i : i64 0]
    [h : i64 0]
    [s : i64 0]
    (while (< i 70)
      (set! (array-ref xs i) (cast (- (* i 97) 3000) : i16))
      (set! i (+ i 1)))
    (while (< s 9)
      (sc (& xs) (&mut out) s (- 70 s))
      (set! h (% (+ (* h 7) (array-ref out (- 69 s))) 1000003))
      (set!
        h
        (%
          (+ (* h 7) (cp (& xs) (&mut out) s (- 70 (* 2 s))) (array-ref out 0))
          1000003))
      (set! s (+ s 1)))
    (% h 256)))