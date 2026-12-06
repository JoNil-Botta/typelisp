(import stdlib.net)
(import stdlib.net.http_exchange as exchange)

(define (adopt-twice [stream : net.TcpStream]) : unit
  (with
    ([_first
        (exchange.exchange-tcp-adapter stream (net.default-limits))
        exchange.close-adapter])
    (exchange.close-adapter
      (exchange.exchange-tcp-adapter stream (net.default-limits)))))