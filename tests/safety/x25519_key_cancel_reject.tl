;; A match on `generate` cannot let a successful key fall out of scope
;; without its cleanup (#7374).
(import stdlib.crypto_x25519 as x)

(define (main) : i64
  (match (x.generate)
    [(KeyErr _) 1]
    [(KeyOk key) 42]))