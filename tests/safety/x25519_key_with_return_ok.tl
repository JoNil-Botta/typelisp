;; A `with` binding cleans the generated key once on an early return (#7374).
(import stdlib.crypto_x25519 as x)

(define (main) : i64
  (match (x.generate)
    [(KeyErr _) 1]
    [(KeyOk key) (with ([owned key x.close-ephemeral]) (return 42))]))