(import stdlib.net.http_auth_wire as wire)
(import stdlib.format)

(define (observe [value : wire.OriginCredential]) : String
  (format.format "{:?}" value))