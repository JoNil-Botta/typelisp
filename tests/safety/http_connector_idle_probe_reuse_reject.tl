(import stdlib.net.http_exchange as exchange)

(define (probe-twice [connection : exchange.HttpExchangeConnection]) : unit
  (with
    ([_first
        (exchange.exchange-connection-probe-idle! connection)
        exchange.exchange-drop-idle-probe])
    (exchange.exchange-drop-idle-probe
      (exchange.exchange-connection-probe-idle! connection))))