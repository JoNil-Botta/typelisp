(import stdlib.net)
(import stdlib.net.http_connector as connector)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.ip)
(import stdlib.net.url)

(define (forge-stream [conn : exchange.HttpExchangeConnection]) : connector.HttpConnectedStream
  (let
    [origin
      (url.HttpOrigin
        (url.HttpSchemeHttp)
        (url.UrlHostIpv4 (ip.ipv4 127 0 0 1))
        80)]
    [pol (connector.HttpPlainTcp)]
    (connector.HttpConnectedStream
      conn
      (net.empty-address)
      origin
      (connector.transport-identity (& origin) (& pol))
      (connector.HttpConnectTimestamps 0 0 0 (net.NoDeadline)))))