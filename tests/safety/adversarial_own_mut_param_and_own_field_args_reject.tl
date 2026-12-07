;; A &mut parameter and a & of its field must not be passed together.
(defstruct P
  (a i64)
  (b i64))

(define (both [p : (&mut P)] [r : (& i64)]) : i64
  (set! p.a 9)
  (deref r))

(define (f [p : (&mut P)]) : i64
  (both p (& p.a)))

(define (main) : i64
  (let
    [p : P (P 1 2)]
    (f (&mut p))))