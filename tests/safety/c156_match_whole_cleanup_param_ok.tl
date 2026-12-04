;; #10517: a match arm that binds a by-value cleanup parameter whole and cleans it discharges the parameter.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (consume [m : Token]) : unit
  (match m
    [t (cleanup-token t)]))

(define (main) : i64
  (consume (Token 3))
  (consume (Token 4))
  cleaned)