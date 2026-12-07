;; &mut borrows of two distinct fields may be passed together.
(defstruct P
  (a i64)
  (b i64))

(define (swap [a : (&mut i64)] [b : (&mut i64)]) : unit
  (let
    [t : i64 (deref a)]
    (set! (deref a) (deref b))
    (set! (deref b) t)))

(define (main) : i64
  (let
    [p : P (P 1 2)]
    (swap (&mut p.a) (&mut p.b))
    (+ (* p.a 10) p.b)))