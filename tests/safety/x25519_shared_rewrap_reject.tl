;; Rewrapping the shared secret in a caller's owning enum and matching it
;; back out does not let an early return skip its cleanup (#7374).
(import stdlib.crypto_x25519 as x)

(defenum Wrap
  (:cleanup close-wrap)
  (Wrapped x.SharedSecret (:owned)))

(define (main) : i64
  (match (x.generate)
    [(KeyErr _) 1]
    [(KeyOk key)
      (let
        [peer (x.public-key (& key))]
        (match (x.agree key (__tl_bytes-view peer 0 32))
          [(AgreementErr _) 2]
          [(Agreed shared)
            (let
              [owned shared]
              (match (Wrapped owned)
                [(Wrapped other) (return 42)]))]))]))