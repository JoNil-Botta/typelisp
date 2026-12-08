(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (emit
    (&
      (format.format
        "{:?}|{:?}|{:?}|{:?}|{:?}|{:?}|{:?}\n"
        7
        -7
        true
        unit
        'x'
        "ab"
        (cast 255 : u8)))))