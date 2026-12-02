(import stdlib.byte_buf)
(import stdlib.crypto_random)

(define (wrong-step [_storage : (MutPtr u8)] [_count : i64]) : crypto_random.CryptoRandomHostStep
  (crypto_random.CryptoRandomHostFilled 0))

(define (main) : i64
  (let
    [buf : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 4))]
    [_result : crypto_random.ResultFillRandom
      (crypto_random.fill-random-with!
        (byte_buf.as-mut-bytes (&mut buf))
        4
        wrong-step)]
    0))