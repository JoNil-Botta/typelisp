;; #10397: overwriting a sibling field does not kill the other field's referent loans.
(defstruct Two
  (:lifetimes r)
  (a (&mut r i64))
  (b (&mut r i64)))

(define (f [p : (&mut r i64)] [q : (&mut r i64)] [s : (&mut r i64)]) : i64
  (let
    [t (Two p q)]
    [inner (&mut (deref t.a))]
    (begin
      (set! t.b s)
      (set! (deref t.a) 1)
      (set! (deref inner) 2)
      0)))

(define (main) : i64
  0)