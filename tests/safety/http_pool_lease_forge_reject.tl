(import stdlib.net)
(import stdlib.net.http_connector as connector)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.http_pool as pool)
(import stdlib.net.ip)
(import stdlib.net.url)

(define (forge-lease [conn : exchange.HttpExchangeConnection]) : pool.HttpPoolLease
  (let
    [origin
      (url.HttpOrigin
        (url.HttpSchemeHttp)
        (url.UrlHostIpv4 (ip.ipv4 127 0 0 1))
        80)]
    [pol (connector.HttpPlainTcp)]
    (pool.HttpPoolLease
      1
      0
      1
      origin
      (connector.transport-identity (& origin) (& pol))
      (net.empty-address)
      0
      0
      false
      conn)))