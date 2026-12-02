(import stdlib.byte_buf)
(import stdlib.crypto_random)

(define (main) : i64
  (let
    [buf : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 4))]
    [_result : crypto_random.CryptoRandomHostStep
      (cfg
        windows
        (crypto_random.windows-random-step (byte_buf.as-mut-bytes (&mut buf)) 4)
        (crypto_random.linux-random-step (byte_buf.as-mut-bytes (&mut buf)) 4))]
    0))