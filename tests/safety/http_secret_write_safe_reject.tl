(import stdlib.crypto_secret as secret)
(import stdlib.net.http_exchange as exchange)

(define (leak
  [connection : exchange.HttpExchangeConnection]
  [frame : (& secret.SecretBytes)]) : exchange.HttpExchangeConnectionIo
  (exchange.write-secret-once! connection frame 0 1))