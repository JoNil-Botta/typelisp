(import stdlib.net.http_connector as connector)
(import stdlib.net.http_exchange as exchange)

(define (unwrap-twice [stream : connector.HttpConnectedStream]) : unit
  (with
    ([_first
        (connector.connected-stream-into-connection stream)
        exchange.exchange-close])
    (exchange.exchange-close
      (connector.connected-stream-into-connection stream))))