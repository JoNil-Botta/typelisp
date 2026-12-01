(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define evaluation-order : i64
  0)

(define (record [digit : i64]) : i64
  (set! evaluation-order (+ (* 10 evaluation-order) digit))
  digit)

(define (main) : unit
  (let
    [rendered
      (format.format
        "{1} {0} {1} {name} {name}"
        (record 1)
        (record 2)
        (format.named name (record 3)))]
    (emit (& rendered))
    (let
      [order : i64 evaluation-order]
      (emit (& (format.format "\n{}\n" order))))))