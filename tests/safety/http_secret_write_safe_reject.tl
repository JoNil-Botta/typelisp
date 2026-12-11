(import stdlib.crypto_secret as secret)
(import stdlib.net.http_exchange as exchange)

(define (leak
  [connection : exchange.HttpExchangeConnection]
  [frame : (& secret.SecretBytes)]) : unit
  (exchange.close-secret-sink-io
    (exchange.write-secret-once! (exchange.SecretSinkIdle connection) frame 0 1)))