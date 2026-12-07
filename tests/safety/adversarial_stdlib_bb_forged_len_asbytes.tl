;; #7063 adversarial stdlib: ByteBuf as-bytes with a forged len past capacity traps.
(import stdlib.byte_buf)

(define (main) : i64
  (let
    [b : byte_buf.ByteBuf (byte_buf.with-capacity 4)]
    (set! b.len 100)
    (byte_buf.bytes-length (byte_buf.as-bytes (& b)))))