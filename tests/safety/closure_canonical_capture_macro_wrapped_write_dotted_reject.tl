;; #9097: the lambda is the expansion of a macro; the place is a dotted field place.
(defmacro (wrap [f : Expr]) : Expr
  f)

(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (make [b : (&mut holder (RefBox keep))]) : (-> (& keep i64) unit)
  (wrap
    (lambda ([q : (& keep i64)]) : unit
      (set! b.value q))))

(define (main) : i64
  0)