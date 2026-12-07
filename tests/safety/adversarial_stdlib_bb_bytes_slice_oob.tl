;; #7063 adversarial stdlib: bytes-slice-view with count i64-max traps.
(import stdlib.byte_buf)

(define (main) : i64
  (let
    [b : byte_buf.ByteBuf (byte_buf.from-string "abcdef")]
    (byte_buf.bytes-length
      (byte_buf.bytes-slice-view
        (byte_buf.as-bytes (& b))
        2
        9223372036854775807))))