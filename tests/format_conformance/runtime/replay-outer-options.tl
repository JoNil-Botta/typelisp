(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (let
    [arguments (format.args "inner={:#06X}/{:.2}" (cast 42 : i64) "text")]
    (emit (& (format.format "{:_^+#24.0X?}" arguments)))))