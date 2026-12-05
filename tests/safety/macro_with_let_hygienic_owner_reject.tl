;; The macro template moves its own hygienic `with` binder into an ordinary
;; `let`; the cleanup owner is matched by its hygienic key (#10782).
(defstruct Res
  (:cleanup drop-res)
  (n i64))

(defmacro (with-res-leak) : Expr
  `(with
    ([r (Res 1) drop-res])
    (let
      [x r]
      0)))

(define (main) : i64
  (with-res-leak))