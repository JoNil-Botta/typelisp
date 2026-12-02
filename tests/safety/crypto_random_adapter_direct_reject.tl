(import stdlib.byte_buf)
(import stdlib.crypto_random.*)

(define (main) : i64
  (let
    [buf : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 4))]
    [_result : CryptoRandomHostStep
      (cfg windows (windows-random-step buf) (linux-random-step buf))]
    0))