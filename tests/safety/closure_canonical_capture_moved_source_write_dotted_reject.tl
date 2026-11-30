;; #9097: the captured `&mut` is used after the closure took it; the place is a dotted field place.
(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (store [p : (& keep i64)] [b : (&mut holder (RefBox keep))]) : unit
  (let
    [put
      (lambda ([q : (& keep i64)]) : unit
        (set! b.value q))]
    (set! b.value p)
    (put p)))

(define (main) : i64
  0)