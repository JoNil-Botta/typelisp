;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

;; A `break` out of a drain over arrays of owners: the body discharges the
;; row it holds, and the drain state cleans the unvisited row on the exit,
;; so the cleanups run 1, 2, 3, 4 (the exit code drops the leading 1).
(define (main) : i64
  (for [row (array (array (Token 1) (Token 2)) (array (Token 3) (Token 4)))]
    (begin
      (for [token row]
        (cleanup-token token))
      (break)))
  (- cleaned 1000))