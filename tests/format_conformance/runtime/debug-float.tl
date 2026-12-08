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
          "{:?}|{:?}|{:?}|{:?}|{:?}|{:?}|{:?}|{:?}|{:?}\n"
          1.0
          -0.0
          0.0001
          0.00001
          1e15
          1e16
          123456789012345680.0
          (/ zero zero)
          (cast 0.1 : f32))))))