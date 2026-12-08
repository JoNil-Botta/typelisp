(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (emit
    (&
      (format.format
        "{}|{}|{}|{}|{}|{}|{}|{}\n"
        1.0
        -0.0
        1e21
        0.0000001
        0.1
        (+ 0.1 0.2)
        (cast 0.1 : f32)
        (cast 16777217.0 : f32)))))