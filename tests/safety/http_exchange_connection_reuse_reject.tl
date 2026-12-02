(import stdlib.byte_buf)
(import stdlib.net.http_exchange as exchange)
(import stdlib.net.http_trailer_policy as policy)
(import stdlib.net.http_types as http)

(define (start [connection : exchange.HttpExchangeConnection]) : exchange.HttpExchangeStart
  (exchange.exchange-start
    connection
    (http.HttpMethod (byte_buf.from-string "GET"))
    (http.HttpRequestTarget (byte_buf.from-string "/"))
    (http.headers-empty)
    (exchange.default-exchange-limits)
    (policy.trailer-policy-empty)))

(define (pipeline [connection : exchange.HttpExchangeConnection]) : unit
  (with
    ([_first (start connection) exchange.exchange-drop-start])
    (exchange.exchange-drop-start (start connection))))