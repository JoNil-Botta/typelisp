;; Rebinding the generated key does not let an early return skip its
;; cleanup (#7374).
(import stdlib.crypto_x25519 as x)

(define (main) : i64
  (match (x.generate)
    [(KeyErr _) 1]
    [(KeyOk key)
      (let
        [owned key]
        (return 42))]))