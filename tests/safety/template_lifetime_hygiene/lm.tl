;; Macros whose templates spell lifetime names (#9722). A free template
;; lifetime names nothing at the definition site, so it never binds a caller
;; lifetime of the same spelling.
(module lm)

(defmacro (view-of [v : Expr]) : i64
  `(let
    [r : (& a i64) ,v]
    (deref r)))

;; The template binds `s` and annotates a borrow of it with that lifetime.
(defmacro (escape-local [v : Expr]) : Expr
  `(let
    [s : i64 ,v]
    [r : (& s i64) (& s)]
    r))