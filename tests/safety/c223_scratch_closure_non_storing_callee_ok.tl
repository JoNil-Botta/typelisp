;; #10863/#11050 positive control: non-storing callee taking a scratch closure, and outer closure stored globally.
(import stdlib.string)

(define (zero) : i64
  0)

(define kept : (-> i64)
  zero)

(define (keep [f : (-> i64)]) : unit
  (set! kept f))

(define (apply-once [f : (-> i64)]) : i64
  (f))

(define (main) : i64
  (let
    [a : i64
      (with-scratch
        (let
          [s : String (string.int->string 1234567)]
          [n : i64 (string.string-length (& s))]
          (apply-once
            (lambda () : i64
              (+ n 13)))))]
    [b : i64
      (with-scratch (string.string-length (& (string.int->string 1234567))))]
    (keep
      (lambda () : i64
        (+ b 15)))
    (+ a (kept))))