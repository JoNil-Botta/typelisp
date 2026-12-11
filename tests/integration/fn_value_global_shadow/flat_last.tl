;; The entry file's flat generated import beside another module's same names.
(import flat_gen)
(import (flat_gen.picker i64))
(import flat_decoy)

(define (main) : i64
  (cond
    [(!= flat_decoy.pick 7) 1]
    [(!= (apply-pick pick 21) 42) 2]
    [(!= (slot 21) 42) 3]
    [(!= (apply-pick slot 21) 42) 4]
    [else 42]))