;; #7063 adversarial stdlib: ByteBuf append into a swapped smaller backing array traps before the raw copy.
(import stdlib.byte_buf)

(define (main) : i64
  (let
    [b : byte_buf.ByteBuf (byte_buf.with-capacity 64)]
    (set! b.len 62)
    (set! b.slots (byte_buf.to-array (byte_buf.with-capacity 2)))
    (byte_buf.len (& (byte_buf.append-string b "hello")))))