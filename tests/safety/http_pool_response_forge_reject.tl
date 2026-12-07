(import stdlib.net)
(import stdlib.net.http_connector as connector)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.http_pool as pool)
(import stdlib.net.ip)
(import stdlib.net.url)

(define (forge-response [resp : exchange.HttpExchangeBody]) : pool.HttpPooledResponse
  (let
    [origin
      (url.HttpOrigin
        (url.HttpSchemeHttp)
        (url.UrlHostIpv4 (ip.ipv4 127 0 0 1))
        80)]
    [pol (connector.HttpPlainTcp)]
    (pool.HttpPooledResponse
      1
      0
      1
      origin
      (connector.transport-identity (& origin) (& pol))
      (net.empty-address)
      0
      0
      false
      false
      (connector.default-phase-deadlines)
      (net.NoDeadline)
      1000
      1024
      resp)))