;; A divisor a dominating test proves non-zero may still be -1: `MIN / -1` and
;; `MIN % -1` keep their overflow trap. A divisor proven positive needs none.
(import stdlib.io)
(import stdlib.string)

(define (div-nonzero [a : i64] [b : i64]) : i64
  (if (!= b 0)
    (/ a b)
    7))

(define (rem-nonzero [a : i64] [b : i64]) : i64
  (if (!= b 0)
    (% a b)
    7))

(define (div-positive [a : i64] [b : i64]) : i64
  (if (> b 0)
    (/ a b)
    7))

(define (div-nonzero-u64 [a : u64] [b : u64]) : u64
  (if (= b (cast 0 : u64))
    (cast 7 : u64)
    (/ a b)))

(define (main) : i64
  (let
    [mode : i64 (string.>int (io.arg 1))]
    [a : i64 (string.>int (io.arg 2))]
    [b : i64 (string.>int (io.arg 3))]
    (cond
      [(= mode 0) (div-nonzero a b)]
      [(= mode 1) (rem-nonzero a b)]
      [(= mode 2)
        (if (= (div-positive a b) (- 0 4611686018427387904))
          42
          1)]
      [else (cast (div-nonzero-u64 (cast a : u64) (cast b : u64)) : i64)])))