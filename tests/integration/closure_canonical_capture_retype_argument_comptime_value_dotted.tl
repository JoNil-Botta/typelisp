;; #9097: an argument closure checked again over its captures folds the comptime value in its body; the place is a dotted field place.
(defstruct Cell
  (value i64))

(define (apply [f : (-> i64 i64)]) : i64
  (f 2))

(define (main) : i64
  (let
    [c (Cell 40)]
    (+
      c.value
      (apply
        (lambda ([n : i64]) : i64
          (begin
            (set! c.value n)
            (comptime (+ 1 1))))))))