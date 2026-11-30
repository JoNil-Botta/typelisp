;; #9097: a field write two projections below the captured `&mut`; the place is a dotted field place.
(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(defstruct Outer
  (:lifetimes keep)
  (inner (RefBox keep)))

(define (make [o : (&mut holder (Outer keep))]) : (Box (-> (& keep i64) unit))
  (box
    (lambda ([q : (& keep i64)]) : unit
      (set! o.inner.value q))))

(define (main) : i64
  0)