(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (main) : i64
  (let
    [nul (byte_buf.to-string (byte_buf.push (byte_buf.with-capacity 1) 0))]
    (io.print "{}" (format.format "a{}é  \r\n" nul)))
  0)