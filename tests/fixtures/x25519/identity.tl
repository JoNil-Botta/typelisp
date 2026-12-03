(import stdlib.crypto_x25519 as x)

;: Built-in equality on the two-word owner. Only identity is comparable.
(define (same-owner? [left : x.SharedSecret] [right : x.SharedSecret]) : bool
  (let
    [same (= left right)]
    (x.close-shared left)
    (x.close-shared right)
    same))