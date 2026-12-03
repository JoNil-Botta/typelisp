(import stdlib.net.http_auth_wire as wire)
(import stdlib.net.http_exchange as exchange)

(define (emit
  [offer : (& offer (wire.SensitiveOffer frame))]
  [sink : (-> i64 (Ptr u8) i64 exchange.HttpExchangeIo)]) : exchange.HttpExchangeIo
  (wire.emit-offer offer 0 sink))