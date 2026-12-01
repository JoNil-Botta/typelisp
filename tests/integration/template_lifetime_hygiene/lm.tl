;; Macros whose templates and operands spell lifetime names (#9722). Template
;; lifetimes resolve at the macro definition; lifetimes in caller operands
;; keep the caller's meaning.
(module lm)

;; The caller's type operand carries the caller's lifetime.
(defmacro (view-type [T : type] [v : Expr]) : i64
  `(let
    [r : ,T ,v]
    (deref r)))

;; The caller's expression operand carries the caller's lifetime.
(defmacro (plus-zero [v : Expr]) : i64
  `(+ 0 ,v))

;; The template binds `s` and borrows it under that lifetime name.
(defmacro (local-view [v : Expr]) : i64
  `(let
    [s : i64 ,v]
    [r : (& s i64) (& s)]
    (deref r)))

;; The template binds `s`; the operand's `s` is still the caller's.
(defmacro (under-s [v : Expr]) : Expr
  `(let
    [s : i64 1]
    [r : (& s i64) (& s)]
    (if (> (deref r) 0)
      ,v
      ,v)))

;; The template binds `s`; a caller type operand spelled `(& s i64)` names the
;; caller's `s`, not the template's local (before #9722 it captured the local
;; and the result was rejected with E0205).
(defmacro (under-s-type [T : type] [v : Expr]) : Expr
  `(let
    [s : i64 1]
    [q : ,T ,v]
    (if (> s 0)
      q
      q)))

;; The generated function binds `a` and `b` in its own signature, and its body
;; names the signature's `a`.
(defmacro (gen-pick [name : Expr]) : Decls
  `(define (,name [x : (& a i64)] [y : (& b i64)]) : (& a i64)
    (let
      [k : (& a i64) x]
      (if (> (deref y) 0)
        k
        x))))

;; Free template lifetimes are renamed in one scope per macro, so nested
;; expansions of the same macro share each spelling: the inner expansion's
;; free `a` is the outer expansion's lambda-bound `a` (#9722).
(defmacro (deep [T : type] [v : Expr]) : Expr
  (match (type-kind T)
    ["unit"
      `(let
        [r : (& a i64) ,v]
        (deref r))]
    [_
      `((lambda ([x : (& a i64)]) : i64
          (lm.deep unit x))
        ,v)]))