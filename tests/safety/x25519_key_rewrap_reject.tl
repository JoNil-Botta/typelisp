;; Rewrapping the generated key in a caller's owning enum and matching it
;; back out does not let an early return skip its cleanup (#7374).
(import stdlib.crypto_x25519 as x)

(defenum Wrap
  (:cleanup close-wrap)
  (Wrapped x.Ephemeral (:owned)))

(define (main) : i64
  (match (x.generate)
    [(KeyErr _) 1]
    [(KeyOk key)
      (let
        [owned key]
        (match (Wrapped owned)
          [(Wrapped other) (return 42)]))]))