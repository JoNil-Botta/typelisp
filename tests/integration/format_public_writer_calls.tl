(import stdlib.format)
(import stdlib.io)

(defstruct Sample
  (value i64))

(define (format-write
  [_value : (& Sample)]
  [formatter : (&mut format.Formatter)]) : unit
  (format.formatter-write-string! formatter "sample"))

(define (capture [_context : i64] [piece : String]) : i64
  (io.eprint "<{}>" piece)
  0)

(define (reject [_context : i64] [_piece : String]) : i64
  77)

(define (literal-status) : i64
  (match (format.format-write-literal-callback "literal" (operands) 0 reject 0)
    [(format.FormatErr status) status]
    [(format.FormatOk) 0]))

(define (one-field-status) : i64
  (let
    [formatter (format.formatter-writer 0 reject)]
    (format.format-stream-value-at! (&mut formatter) 42 32 0 0 0 0 0 0 0 0 "")
    formatter.status))

(define (resolved-field-status) : i64
  (let
    [formatter (format.formatter-writer 0 reject)]
    (format.format-stream-value-at-resolved!
      i64
      (&mut formatter)
      42
      32
      0
      0
      0
      0
      0
      i64
      0
      0
      i64
      0
      "")
    formatter.status))

(define (default-owner-status) : i64
  (let
    [formatter (format.formatter-writer 0 reject)]
    [value (Sample 42)]
    (format.format-stream-value-at-default-resolved!
      Sample
      (&mut formatter)
      value
      32
      0
      0
      0
      0
      0
      i64
      0
      0
      i64
      0
      "")
    formatter.status))

(define (direct-owner-status) : i64
  (let
    [formatter (format.formatter-writer 0 reject)]
    [value (Sample 42)]
    (format.format-stream-direct-owner-at-resolved!
      Sample
      (&mut formatter)
      value)
    formatter.status))

(define (main) : i64
  (io.print-to-fd 1 false capture "v={}" 42)
  (io.print-to-fd 2 false capture "z={}" 44)
  (io.println-to-fd 2 capture "w={}" 43)
  (if (and
    (= (literal-status) 77)
    (= (one-field-status) 77)
    (= (resolved-field-status) 77)
    (= (default-owner-status) 77)
    (= (direct-owner-status) 77))
    42
    1))