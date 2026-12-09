(import stdlib.format)

(defstruct DuplicateWriter
  (value i64))

(define (format-write
  [_value : (& value DuplicateWriter)]
  [formatter : (&mut formatter format.Formatter)]) : unit
  (format.formatter-write-string! formatter "plain"))

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (format-write-DuplicateWriter
  [_value : (& value DuplicateWriter)]
  [formatter : (&mut formatter format.Formatter)]) : unit
  (format.formatter-write-string! formatter "qualified"))

(define (main) : i64
  (format.format "{}" (DuplicateWriter 1))
  0)