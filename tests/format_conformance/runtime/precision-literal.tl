(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (emit (& (format.format "[{:>5.2}] [{:.0}]" "abcd" "abcd"))))