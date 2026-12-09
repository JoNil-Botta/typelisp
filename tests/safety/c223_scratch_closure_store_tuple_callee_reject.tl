;; #10863: with-scratch closure wrapped in a tuple stored to a global via a callee must be rejected.
(import stdlib.string)

(define (zero) : i64
  0)

(define kept-tuple : (Tuple i64 (-> i64))
  (tuple 0 zero))

(define (keep-tuple [v : (Tuple i64 (-> i64))]) : unit
  (set! kept-tuple v))

(define (main) : i64
  (with-scratch
    (let
      [s : String (string.int->string 1234567)]
      [n : i64 (string.string-length (& s))]
      (keep-tuple
        (tuple
          1
          (lambda () : i64
            n)))
      0))
  ((tuple-ref kept-tuple 1)))