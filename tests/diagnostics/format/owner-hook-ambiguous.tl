(import stdlib.format)

(defstruct DuplicateDisplay
  (value i64))

(define (to-string [_value : (& value DuplicateDisplay)]) : String
  "plain")

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (to-string-DuplicateDisplay [_value : (& value DuplicateDisplay)]) : String
  "qualified")

(define (main) : i64
  (format.format "{}" (DuplicateDisplay 1))
  0)