;; #9097: a lambda parameter shadows the enclosing binding, which is not captured; the place is a dotted field place.
(defstruct Cell
  (value i64))

(define (main) : i64
  (let
    [c (Cell 42)]
    [f
      ;; Only written: the lint does not count a field write as a use.
      ;; lint-allow: unused-variable
      (lambda ([c : Cell]) : i64
        (set! c.value 7)
        0)]
    (+ (f (Cell 1)) c.value)))