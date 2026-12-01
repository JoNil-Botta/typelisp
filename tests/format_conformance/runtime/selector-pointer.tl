(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (let
    [null : (Ptr i64) (ptr-null : (Ptr i64))]
    [rendered
      (unsafe
        (format.format "{:p}" null))]
    (emit (& rendered))))