;; #10616 control: a capturing closure made inside the arena has its
;; environment there; a callee that stores it into a global is rejected.
(import stdlib.string)

(define (zero) : i64
  0)

(define kept : (-> i64)
  zero)

(define (keep [f : (-> i64)]) : i64
  (set! kept f)
  0)

(define (main) : i64
  (with-arena
    r
    (let
      [n : i64 (string.string-length (& (string.int->string 1234567)))]
      (keep
        (lambda () : i64
          n)))))