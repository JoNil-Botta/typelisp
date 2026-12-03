(import stdlib.io)

;; `xs` is read only through its two words, after a loop it is live across
;; but never used in. Its words become scalar parameters and keep their
;; incoming registers instead of a frame copy. The negative-count branch
;; recurses to keep an emitted function boundary without passing `xs`.
(define (tail-sum [xs : (& (Slice i64))] [n : i64]) : i64
  (if (< n 0)
    (let
      [fallback : (Array i64 1) (array n)]
      (+ 1 (tail-sum (& fallback) (+ n 1))))
    (let
      [acc : i64 0]
      [i : i64 0]
      (while (< i n)
        (set! acc (+ (* acc 3) i))
        (set! i (+ i 1)))
      (+ acc (+ (* 100 (array-ref xs 1)) (length xs))))))

;; The first word of `xs` is also copied into an argument of a call that takes
;; a float, which keeps that copy in memory. The copy stays out of the word's
;; coalesce class, so the loop below still reads the pointer from a register.
(define (probe [p : (& i64)] [s : f64]) : f64
  (if (< s 0.0)
    (probe p (+ s 1.0))
    (+ s (cast (deref p) : f64))))

(define (scan [xs : (& (Slice i64))] [n : i64] [s : f64]) : f64
  (let
    [first : f64 (probe (& (array-ref xs 0)) s)]
    [acc : i64 0]
    [i : i64 0]
    (while (< i n)
      (set! acc (+ acc (* (array-ref xs i) (+ i 3))))
      (set! i (+ i 1)))
    (+ first (cast acc : f64))))

(define (main) : i64
  (let
    [n : i64 (io.arg-count)]
    [a : (Array i64 3) (array n (+ n 6) 9)]
    (if (and
      (= (tail-sum (& a) 4) (+ 21 (* 100 (+ n 6))))
      (= (cast (scan (& a) 3 0.5) : i64) (+ (* 8 n) 69)))
      42
      1)))