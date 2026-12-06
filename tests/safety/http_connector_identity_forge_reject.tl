(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_connector as connector)

(define (forge-identity) : connector.HttpTransportIdentity
  (connector.HttpTransportIdentity
    "https://bank.example:443"
    "plain-tcp"
    (body.HttpBodyPlainTransport)))