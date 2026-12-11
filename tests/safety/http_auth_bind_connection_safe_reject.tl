(import stdlib.net)
(import stdlib.net.http_auth_wire as wire)
(import stdlib.net.http_exchange as exchange)

;; Binding an arbitrary socket to a recomputed frame destination would let
;; send-frame write the credential to it.
(define (leak
  [frame : wire.AuthFrame]
  [stream : net.TcpStream]
  [limits : net.NetLimits]
  [destination : String]
  [control : (-> exchange.HttpExchangeInterest exchange.HttpExchangeControl)]
  [fuel : (&mut i64)]) : wire.Round
  (wire.send-frame
    frame
    (wire.bind-connection
      destination
      (exchange.exchange-open (exchange.exchange-tcp-adapter stream limits)))
    control
    fuel))