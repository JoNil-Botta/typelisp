(import stdlib.net.http_auth_wire as wire)

(define (rebind [choice : (&mut wire.OriginCredential)]) : unit
  (set! choice.has-realm false))

(define (main) : i64
  0)