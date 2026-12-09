;; #10863: with-scratch closure in a fixed array stored to a global via a callee must be rejected.
(import stdlib.string)

(define (zero) : i64
  0)

(define kept-arr : (Array (-> i64) 1)
  (array zero))

(define (keep-arr [v : (Array (-> i64) 1)]) : unit
  (set! kept-arr v))

(define (main) : i64
  (with-scratch
    (let
      [s : String (string.int->string 1234567)]
      [n : i64 (string.string-length (& s))]
      (keep-arr
        (array
          (lambda () : i64
            n)))
      0))
  ((array-ref kept-arr 0)))