;; A generated `define` names lifetime `a` in its parameter type `(RB a)` and
;; in a body annotation `(& a i64)`; the body names the signature's lifetime
;; (#9722).
(defstruct RB
  (:lifetimes a)
  (value (& a i64)))

(defmacro (gen-read [name : Expr]) : Decls
  `(define (,name [b : (RB a)]) : i64
    (let
      [r : (& a i64) b.value]
      (deref r))))

(gen-read rd)

(define (main) : i64
  (let
    [v : i64 42]
    (rd (RB (& v)))))