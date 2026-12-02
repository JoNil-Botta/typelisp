(import stdlib.crypto_random)

(define (main) : i64
  (let
    [_step : (-> (MutPtr u8) i64 crypto_random.CryptoRandomHostStep)
      (cfg
        windows
        crypto_random.windows-random-step
        crypto_random.linux-random-step)]
    0))