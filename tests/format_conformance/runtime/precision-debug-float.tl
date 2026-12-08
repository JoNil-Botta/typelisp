(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (emit
    (&
      (format.format
        "{:.1?}|{:.0?}|{:.3?}|{:.2?}|{:.1?}\n"
        2.25
        0.5
        1e21
        0.00001
        (cast 7 : i64)))))