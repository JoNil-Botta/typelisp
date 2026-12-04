;; A callee that takes the generated key by value owns its cleanup and
;; cannot return without it (#7374).
(import stdlib.crypto_x25519 as x)

(define (discard [owner : x.Ephemeral]) : i64
  (return 42))

(define (main) : i64
  (match (x.generate)
    [(KeyErr _) 1]
    [(KeyOk key) (discard key)]))