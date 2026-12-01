(import stdlib.format)
(import stdlib.io)

(define evaluation-order : i64
  0)

(define (record [digit : i64]) : i64
  (set! evaluation-order (+ (* evaluation-order 10) digit))
  digit)

(define (main) : unit
  (let
    [arguments (format.args "{1}/{0}/{1}" (record 1) (record 2))]
    [before-replay : i64 evaluation-order]
    (io.println "{}" before-replay)
    (io.println arguments)
    (io.println arguments)
    (let
      [after-replay : i64 evaluation-order]
      (io.println "{}" after-replay))))