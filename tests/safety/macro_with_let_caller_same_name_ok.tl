;; The macro's hygienic `with` binder `r` and the caller's local `r` render the
;; same, but they are different bindings: the caller's `r` is a plain i64 that
;; an ordinary `let` may hold (#10782).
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
  (let
    [r : i64 42]
    (with-res r)))