(import stdlib.net.http_connector as connector)
(import stdlib.net.tls_stream as tls)

;: A system-trust session cannot be handed a configuration from other anchors
;: after it is built.
(define (swap [config : tls.TlsConfig]) : connector.HttpTlsSession
  (let
    [session : connector.HttpTlsSession
      (connector.tls-session
        (connector.HttpTlsVerified (connector.tls-profile-system)))]
    (set! session.config (connector.HttpTlsSessionLoaded config))
    session))

(define (main) : i64
  42)