;; #10863/#11050: with-scratch closure stored into a global via a callee must be rejected (E0205).
(import stdlib.string)

(define (zero) : i64
  0)

(define kept : (-> i64)
  zero)

(define (keep [f : (-> i64)]) : unit
  (set! kept f))

(define (main) : i64
  (with-scratch
    (let
      [s : String (string.int->string 1234567)]
      [n : i64 (string.string-length (& s))]
      (keep
        (lambda () : i64
          n))
      0))
  (kept))