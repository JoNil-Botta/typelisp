;; A generated `define` names lifetime `a` in an enum parameter `(MR a)`, a
;; reference parameter and the return type; a `match` arm returning the enum's
;; reference meets the signature's lifetime (#9722).
(defenum MR
  (:lifetimes a)
  (NoRef)
  (SomeRef (& a i64)))

(defmacro (gen-un [name : Expr]) : Decls
  `(define (,name [m : (MR a)] [d : (& a i64)]) : (& a i64)
    (match m
      [(SomeRef r) r]
      [NoRef d])))

(gen-un un)

(define (main) : i64
  (let
    [v : i64 42]
    [w : i64 1]
    (deref (un (SomeRef (& v)) (& w)))))