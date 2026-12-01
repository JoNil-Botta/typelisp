;; A generated `define` names lifetime `a` as a nominal argument `(RB a)` and in
;; its reference return type `(& a i64)`; both spellings are one signature
;; lifetime (#9722).
(defstruct RB
  (:lifetimes a)
  (value (& a i64)))

(defmacro (gen-get [name : Expr]) : Decls
  `(define (,name [b : (RB a)]) : (& a i64)
    b.value))

(gen-get get)

(define (main) : i64
  (let
    [v : i64 42]
    [b (RB (& v))]
    (deref (get b))))