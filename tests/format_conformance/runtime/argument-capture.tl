(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (let
    ;; Referenced by the generated lexical capture.
    ;; lint-allow: unused-variable
    [type : i64 7]
    (emit (& (format.format "{type}/{type}")))))