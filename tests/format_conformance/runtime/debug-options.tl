(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (emit
    (&
      (format.format
        "[{:>8?}][{:<5?}][{:>6?}][{:+?}][{:08.2?}][{:^9?}][{:_<6?}]\n"
        "ab"
        'c'
        42
        5
        -1.5
        true
        unit))))