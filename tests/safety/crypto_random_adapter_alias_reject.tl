(import stdlib.byte_buf)
(import stdlib.crypto_random as random)

(define (main) : i64
  (let
    [buf : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 4))]
    [_result : random.CryptoRandomHostStep
      (cfg
        windows
        (random.windows-random-step (byte_buf.as-bytes (& buf)))
        (random.linux-random-step (byte_buf.as-bytes (& buf))))]
    0))