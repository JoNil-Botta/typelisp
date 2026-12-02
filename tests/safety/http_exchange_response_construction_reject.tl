(import stdlib.net.http_exchange as exchange)

(define (forge-response [cursor : exchange.HttpExchangeBodyCursor]) : exchange.HttpExchangeBody
  (exchange.HttpExchangeBody cursor))