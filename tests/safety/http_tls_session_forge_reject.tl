(import stdlib.arena)
(import stdlib.net.http_connector as connector)
(import stdlib.net.tls_stream as tls)

;: A session naming system trust cannot carry a configuration built from
;: other anchors: only `connector.tls-session` builds one.
(define (forge [config : tls.TlsConfig]) : connector.HttpTlsSession
  (connector.HttpTlsSession
    (arena.current)
    (connector.HttpTlsVerified (connector.tls-profile-system))
    (connector.HttpTlsSessionLoaded config)))

(define (main) : i64
  42)