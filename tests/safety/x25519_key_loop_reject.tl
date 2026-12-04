;; Moving the generated key into an array does not let an early return
;; from the loop over it skip its cleanup (#7374).
(import stdlib.crypto_x25519 as x)

(define (main) : i64
  (match (x.generate)
    [(KeyErr _) 1]
    [(KeyOk key)
      (for [owned (array key)]
        (return 42))
      42]))