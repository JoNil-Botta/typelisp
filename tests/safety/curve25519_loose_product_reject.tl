(import stdlib.crypto_curve25519_field as fe)

(define (square-loose
  [dst : fe.Tight]
  [x : fe.Loose]
  [work : fe.FieldWorkspace]) : unit
  (unsafe
    (fe.square! dst x work)))