;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

;; Owners inside boxed elements: the body discharges the box it holds, and the
;; drain state cleans the contents of the unvisited boxes.
(define (main) : i64
  (for [boxed (array (box (Token 1)) (box (Token 2)) (box (Token 3)))]
    (begin
      (match boxed
        [(box token) (cleanup-token token)])
      (break)))
  cleaned)