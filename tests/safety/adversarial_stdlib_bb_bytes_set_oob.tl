;; #7063 adversarial stdlib: bytes-set! at the view length traps.
(import stdlib.byte_buf)

(define (main) : i64
  (let
    [b : byte_buf.ByteBuf (byte_buf.from-string "abcdef")]
    (byte_buf.bytes-set! (byte_buf.as-mut-bytes (&mut b)) 6 (cast 1 : u8))
    42))