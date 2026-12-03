(import stdlib.net.http_auth_wire as wire)
(import stdlib.byte_buf)

(define (rebind [choice : (&mut wire.OriginCredential)]) : unit
  (set! choice.realm (byte_buf.from-string "")))

(define (main) : i64
  0)