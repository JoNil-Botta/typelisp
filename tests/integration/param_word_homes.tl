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

(define (main) : i64
  (let
    [n : i64 (io.arg-count)]
    [a : (Array i64 3) (array n (+ n 6) 9)]
    (if (= (tail-sum (& a) 4) (+ 21 (* 100 (+ n 6))))
      42
      1)))