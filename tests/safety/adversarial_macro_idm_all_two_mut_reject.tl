;; #7863 metamorphic macro corpus: every value expression is wrapped in an identity macro;
;; the program must be rejected (E0207) exactly like the hand-written form.
(defmacro (c200-idm [e : Expr]) : Expr
  e)

(defstruct Counter
  (n i64))

(define (both [a : (&mut Counter)] [b : (&mut Counter)]) : i64
  (c200-idm
    (begin
      (c200-idm (set! a.n (c200-idm (+ (c200-idm a.n) (c200-idm b.n)))))
      (c200-idm a.n))))

(define (main) : i64
  (c200-idm
    (let
      [c (c200-idm (Counter 4))]
      (c200-idm (both (c200-idm (&mut c)) (c200-idm (&mut c)))))))