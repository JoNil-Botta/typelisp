;; #9097: a returned closure writes a field of its own by-value capture; the place is a dotted field place.
(defstruct Cell
  (value i64))

;; Only written: the lint does not count a field write as a use.
;; lint-allow: unused-variable
(define (make [c : Cell]) : (-> i64 i64)
  (lambda ([n : i64]) : i64
    (set! c.value n)
    n))

(define (main) : i64
  ((make (Cell 1)) 42))