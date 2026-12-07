;; &mut of one field and & of another may be passed together.
(defstruct P
  (a i64)
  (b i64))

(define (f [a : (&mut i64)] [b : (& i64)]) : i64
  (set! (deref a) 10)
  (+ (deref a) (deref b)))

(define (main) : i64
  (let
    [p : P (P 1 2)]
    (f (&mut p.a) (& p.b))))