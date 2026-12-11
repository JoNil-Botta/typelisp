(import stdlib.crypto_secret as secret)
(import stdlib.net.http_auth_wire as wire)

(define (observe [frame : (& wire.AuthFrame)]) : i64
  (secret.bytes-length (& frame.bytes)))