;; #9097: the closure is passed as a plain function argument; the place is a dotted field place.
(defstruct Cell
  (value i64))

(define (take [f : (-> i64 unit)]) : unit
  (f 3))

(define (bump [c : (&mut h Cell)]) : unit
  (take
    (lambda ([n : i64]) : unit
      (set! c.value n))))

(define (main) : i64
  0)