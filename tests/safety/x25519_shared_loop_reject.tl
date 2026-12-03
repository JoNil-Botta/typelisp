;; Moving the shared secret into an array does not let an early return from
;; the loop over it skip its cleanup (#7374).
(import stdlib.crypto_x25519 as x)

(define (main) : i64
  (match (x.generate)
    [(KeyErr _) 1]
    [(KeyOk key)
      (let
        [peer (x.public-key (& key))]
        (match (x.agree key (__tl_bytes-view peer 0 32))
          [(AgreementErr _) 2]
          [(Agreed shared)
            (for [owned (array shared)]
              (return 42))
            42]))]))