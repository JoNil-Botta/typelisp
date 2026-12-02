;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

;; Owners inside tuple elements: the body discharges the slot of the element
;; it holds, and the drain state cleans the owners in the unvisited tuples.
(define (main) : i64
  (for [pair
    (array (tuple (Token 1) 7) (tuple (Token 2) 8) (tuple (Token 3) 9))]
    (begin
      (match pair
        [(tuple token _) (cleanup-token token)])
      (break)))
  cleaned)