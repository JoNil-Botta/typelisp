(import emit)
(import stdlib.byte_buf)
(import stdlib.io)

(define (main) : i64
  (if (= (io.arg-count) 3)
    (let
      [directory : String (io.arg 1)]
      [out : byte_buf.ByteBuf (emit.generate (& directory))]
      (io.write-file (io.arg 2) (byte_buf.as-bytes (& out)))
      0)
    (begin
      (io.eprintln "usage: generate <pinned-input-directory> <output.tl>")
      2)))