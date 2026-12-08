(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (emit
    (&
      (format.format
        "[{:.3}][{:8.3}][{:.0}][{:<5.1}][{:.2}]\n"
        42
        -7
        0
        (cast 9 : u8)
        true))))