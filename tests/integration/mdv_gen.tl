;; mdv_gen.tl - declaration macros generating `defdispatch` forms whose variant
;; is a free template name (#10623).
(define (dv [x : i64]) : i64
  (* x 2))

(defmacro (gen-def) : Decls
  `(defdispatch twd (scalar dv)))