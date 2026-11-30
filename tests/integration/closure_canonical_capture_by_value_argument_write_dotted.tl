;; #9097: a closure passed as an argument writes a field of its own by-value capture; the place is a dotted field place.
(defstruct Cell
  (value i64))

(define (take [f : (-> i64 unit)]) : unit
  (f 3))

(define (main) : i64
  (let
    [c (Cell 42)]
    (take
      (lambda ([n : i64]) : unit
        (set! c.value n)))
    c.value))