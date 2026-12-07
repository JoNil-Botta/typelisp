;; Model module for the adversarial_surface safety cases.
(module adversarial_surface_model)

(defstruct Secret
  (pub i64)
  (key i64 (:opaque)))

(defstruct Sealed
  (:opaque)
  (v i64))

(defenum Tok
  (:opaque)
  (TA i64)
  (TB))

(define (make [v : i64]) : Secret
  (Secret v 99))

(define (key-of [s : (& Secret)]) : i64
  s.key)

(defmacro (peek-key [s : Expr]) : Expr
  `(key-of (& ,s)))

(define (helper) : i64
  40)

(defmacro (with-tmp [e : Expr]) : Expr
  `(let
    [tmp : i64 2]
    (+ tmp ,e)))

(defmacro (call-helper) : Expr
  `(helper))

(defmacro (trusted [e : Expr]) : Expr
  `(unsafe
    ,e))

(defmacro (read-raw [p : Expr]) : Expr
  `(unsafe
    (ptr-read ,p)))