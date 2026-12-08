(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (emit
    (&
      (format.format
        "[{:<05}][{:^+06}][{:_>06}][{:<07.2}][{:*^05}]\n"
        42
        7
        -3
        -1.5
        "ab"))))