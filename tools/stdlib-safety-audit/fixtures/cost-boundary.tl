(import cost)
(import stdlib.io)
(import stdlib.string)

(define (main) : i64
  (cost.start! 1)
  (cost.charge!)
  (let
    [mode (io.arg 1)]
    (when (string.eq (& mode) "work") (cost.charge!))
    (cost.report
      "fixture"
      (if (string.eq (& mode) "allocation")
        1
        1048576))
    0))