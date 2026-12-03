;; A wildcard arm cannot drop the generated key on an early return (#7374).
(import stdlib.crypto_x25519 as x)

(define (main) : i64
  (match (x.generate)
    [(KeyErr _) 1]
    [(KeyOk _) (return 42)]))