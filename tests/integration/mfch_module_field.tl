(import mfch_gm)

(define (main) : i64
  (let
    [s : mfch_gm.S (mfch_gm.S 3)]
    (mfch_gm.close-s s))
  mfch_gm.n)