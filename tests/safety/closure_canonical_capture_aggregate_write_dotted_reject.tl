;; #9097: the closure is stored in a returned struct; the place is a dotted field place.
(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(defstruct WBox
  (:lifetimes keep)
  (f (-> (& keep i64) unit)))

(define (make [b : (&mut holder (RefBox keep))]) : (WBox keep)
  (WBox
    (lambda ([q : (& keep i64)]) : unit
      (set! b.value q))))

(define (main) : i64
  0)