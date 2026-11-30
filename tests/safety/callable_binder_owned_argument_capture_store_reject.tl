;; #9098: an argument at a lifetime the lambda owns cannot be stored through a
;; captured `&mut`: the ownership graph relies on it.
(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (store [p : (& keep i64)] [b : (&mut holder (RefBox keep))]) : unit
  (let
    [put
      (lambda ([q : (& independent i64)]) : unit
        (set! b.value q))]
    (put p)))

(define (main) : i64
  0)