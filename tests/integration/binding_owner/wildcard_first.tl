(import decoy)
(import ops.*)
(import ops.step as selected)

(defmacro (from-scope) : i64
  `(invoke step))

(define (main) : i64
  (when (!= decoy.step 7) (return 5))
  (let
    [step : i64 77]
    (when (!= (from-scope) 42) (return 1))
    (when (!= step 77) (return 2)))
  (when (!= (invoke selected) 42) (return 3))
  (when (!= (invoke callback) 42) (return 4))
  (invoke step))