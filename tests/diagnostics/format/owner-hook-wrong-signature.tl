(import stdlib.format)

(defstruct WrongDisplay
  (value i64))

;; Owner hooks must borrow the displayed value.
(define (to-string [_value : WrongDisplay]) : String
  "wrong")

(define (main) : i64
  (format.format "{}" (WrongDisplay 1))
  0)