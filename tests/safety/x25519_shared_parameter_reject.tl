;; A callee that takes the shared secret by value owns its cleanup and
;; cannot return without it (#7374).
(import stdlib.crypto_x25519 as x)

(define (discard [owner : x.SharedSecret]) : i64
  (return 42))

(define (main) : i64
  (match (x.generate)
    [(KeyErr _) 1]
    [(KeyOk key)
      (let
        [peer (x.public-key (& key))]
        (match (x.agree key (__tl_bytes-view peer 0 32))
          [(AgreementErr _) 2]
          [(Agreed shared) (discard shared)]))]))