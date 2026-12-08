(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (let
    [zero : f64 0.0]
    (emit
      (&
        (format.format
          "[{:+}][{:+}][{}][{:08.3}][{:+.0}][{:+}][{:+05}]\n"
          -0.0
          0.0
          -0.0
          -1.5
          2.5
          (/ zero zero)
          0.5)))))