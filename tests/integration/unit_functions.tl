(define (noop) : unit
  unit)

(define (branch-unit [b : bool]) : unit
  ;; lint-allow: identical-if-branches -- a unit-typed if is under test
  (if b
    unit
    unit))

(define (main) : i64
  (let
    [x : unit unit]
    x)
  (noop)
  (branch-unit true)
  7)