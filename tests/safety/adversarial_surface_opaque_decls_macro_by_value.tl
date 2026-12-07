;; A Decls macro cannot emit a struct holding an opaque type by value.
(import adversarial_surface_model as om)

(defmacro (mk-holder) : Decls
  `(defstruct Holder
    (s om.Sealed)))

(mk-holder)

(define (main) : i64
  0)