;; #9097: a let closure typed again on another closure route folds the comptime value in its body; the place is a dotted field place.
(defstruct Cell
  (value i64))

(defstruct Named
  (label String)
  (weight i64))

(define (weigh [named : (& Named)]) : i64
  named.weight)

;; Only written: the lint does not count a field write as a use.
;; lint-allow: unused-variable
(define (bump [c : (&mut h Cell)] [owned : Named]) : unit
  ((lambda () : unit
      (let
        [put
          (lambda ([n : i64]) : unit
            (begin
              (set! c.value (weigh (& owned)))
              (set! c.value (+ n (comptime (+ 40 1))))))]
        (put 1)))))

(define (main) : i64
  (let
    [c (Cell 1)]
    (bump (&mut c) (Named "weight" 1))
    c.value))