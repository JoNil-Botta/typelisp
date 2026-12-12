(import decoy)
(import generator)
(import (generator.make-ops))

(define (main) : i64
  (when (!= (invoke step) 42) (return 1))
  (when (!= (invoke callback) 42) (return 2))
  (callback 41))