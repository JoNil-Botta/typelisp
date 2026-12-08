;; #7063 adversarial stdlib: ByteBuf push with a negative forged len traps.
(import stdlib.byte_buf)

(define (main) : i64
  (let
    [b : byte_buf.ByteBuf (byte_buf.with-capacity 4)]
    (set! b.len -2)
    (byte_buf.len (& (byte_buf.push b (cast 1 : u8))))))