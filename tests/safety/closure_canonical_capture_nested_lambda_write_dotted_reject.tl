;; #9097: the field write sits in a lambda nested in the returned one; the place is a dotted field place.
(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (make [b : (&mut holder (RefBox keep))]) : (-> (& keep i64) unit)
  (lambda ([q : (& keep i64)]) : unit
    (let
      [inner
        (lambda ([r : (& keep i64)]) : unit
          (set! b.value r))]
      (inner q))))

(define (main) : i64
  0)