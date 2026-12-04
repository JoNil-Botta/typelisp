;; #10517: a match arm that binds a by-value cleanup parameter whole but never cleans it leaves the obligation undischarged.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (consume [m : Token]) : unit
  (match m
    [t unit]))

(define (main) : i64
  (consume (Token 3))
  cleaned)