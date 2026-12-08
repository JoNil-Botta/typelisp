(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (let
    [zero : f64 0.0]
    [nan : f64 (/ zero zero)]
    [inf : f64 (/ 1.0 zero)]
    [neg-inf : f64 (/ -1.0 zero)]
    (emit
      (&
        (format.format
          "[{}][{}][{}][{:+}][{:>6}][{:<6}][{:.2}][{:e}][{:?}]\n"
          inf
          neg-inf
          nan
          inf
          inf
          nan
          neg-inf
          inf
          (cast inf : f32))))))