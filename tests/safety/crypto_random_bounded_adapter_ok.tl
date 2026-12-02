(import stdlib.byte_buf)
(import stdlib.crypto_random as random)

(define (main) : i64
  (let
    [buf : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 4))]
    [step : (-> (&mut chunk bytes) random.CryptoRandomHostStep)
      (cfg windows random.windows-random-step random.linux-random-step)]
    (let
      [_step-result : random.CryptoRandomHostStep
        (cfg
          windows
          (random.windows-random-step (byte_buf.as-mut-bytes (&mut buf)))
          (random.linux-random-step (byte_buf.as-mut-bytes (&mut buf))))]
      (match (random.fill-random-with!
        (byte_buf.as-mut-bytes (&mut buf))
        4
        step)
        [(random.OkFillRandom) 0]
        [(random.ErrFillRandom _) 1]))))