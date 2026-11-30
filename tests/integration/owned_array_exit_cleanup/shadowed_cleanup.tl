;; A local that shadows the cleanup function name at the `return` does not
;; capture the drain: 5 + 123 = 128.
;; Each cleanup hook appends its digit, so `cleaned` records the order.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (run) : i64
  (for [t (array (Token 1) (Token 2) (Token 3))]
    (cleanup-token t)
    (let
      [cleanup-token : i64 5]
      (return cleanup-token)))
  0)

(define (main) : i64
  (+ (run) cleaned))