;; #9097: a local alias of the closure is returned; the place is a dotted field place.
(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (make [b : (&mut holder (RefBox keep))]) : (-> (& keep i64) unit)
  (let
    [f
      (lambda ([q : (& keep i64)]) : unit
        (set! b.value q))]
    (let
      [g f]
      g)))

(define (main) : i64
  0)