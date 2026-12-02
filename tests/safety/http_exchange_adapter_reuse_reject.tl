(import stdlib.net.http_exchange as exchange)

(define (open-twice [adapter : exchange.HttpExchangeAdapter]) : unit
  (with
    ([_first (exchange.exchange-open adapter) exchange.exchange-close])
    (exchange.exchange-close (exchange.exchange-open adapter))))