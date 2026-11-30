;; #9097: a returned closure whose only use of the captured `&mut` is a field write; the place is a dotted field place.
(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (make [b : (&mut holder (RefBox keep))]) : (-> (& keep i64) unit)
  (lambda ([q : (& keep i64)]) : unit
    (set! b.value q)))

(define (main) : i64
  0)