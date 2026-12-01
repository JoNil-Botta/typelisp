(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (main) : unit
  (let
    [value : i64 7]
    [arguments (format.args "{name}/{name}" (format.named name value))]
    [rendered (format.format arguments)]
    (io.stdout-write (byte_buf.str-as-bytes (& rendered)))))