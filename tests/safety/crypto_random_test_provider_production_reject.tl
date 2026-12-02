(import stdlib.byte_buf)
(import stdlib.crypto_random)

(define (main) : i64
  (let
    [buf : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 4))]
    [_result : crypto_random.ResultFillRandom
      (crypto_random.fill-random-with!
        (byte_buf.as-mut-bytes (&mut buf))
        4
        crypto_random.test-host-partial)]
    0))