;; A `let` inside a macro-generated `with` scope (#10782). The `with` binder is a
;; hygienic macro key; the ordinary-let cleanup-owner check must compare it by
;; key instead of rendering it through the intern pool, which aborted.
(defstruct Res
  (:cleanup drop-res)
  (n i64))

(defmacro (with-res [body : Expr]) : Expr
  `(with
    ([r (Res 1) drop-res])
    (let
      [x : i64 ,body]
      x)))

(define (main) : i64
  (with-res 42))