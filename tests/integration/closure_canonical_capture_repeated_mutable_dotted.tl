;; #9097: an exclusive local closure is called twice; the place is a dotted field place.
(defstruct Cell
  (value i64))

;; Only written: the lint does not count a field write as a use.
;; lint-allow: unused-variable
(define (bump [c : (&mut h Cell)]) : unit
  (let
    [f
      (lambda ([n : i64]) : unit
        (set! c.value n))]
    (f 41)
    (f 42)))

(define (main) : i64
  (let
    [c (Cell 1)]
    (bump (&mut c))
    c.value))