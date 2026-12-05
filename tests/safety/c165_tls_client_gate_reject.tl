(import stdlib.net.tls_client as tls)
(import stdlib.net.tls_wire as wire)
(import stdlib.byte_buf as buf)

(define (bypass [c : (&mut tls.Client)]) : bool
  (tls.seal! c wire.content-type-application-data (buf.str-as-bytes "early")))

(define (main) : i64
  0)