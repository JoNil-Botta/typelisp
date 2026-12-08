(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (emit
    (&
      (format.format
        "{:#?}|{:#?}|{:#?}|{:#?}|{:#?}|{:#?}\n"
        -7
        false
        unit
        'x'
        "ab"
        1.5))))