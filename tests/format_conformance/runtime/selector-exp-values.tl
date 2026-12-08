(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (emit
    (&
      (format.format
        "{:e}|{:e}|{:.2e}|{:E}|{:e}|{:e}|{:.0e}|{:+e}|{:e}\n"
        0.0
        1234
        1234.5
        0.00012
        -5
        100
        2500
        7
        (cast 1.5 : f32)))))