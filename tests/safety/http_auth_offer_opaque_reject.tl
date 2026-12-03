(import stdlib.net.http_auth_wire as wire)
(import stdlib.crypto_secret as secret)

(define (observe [offer : (& offer (wire.SensitiveOffer frame))]) : i64
  (secret.bytes-length offer.frame))