(import stdlib.ssh_private_key_format as key)
(import stdlib.crypto_secret as secret)

(define (escape [env : key.Envelope]) : i64
  (let
    [borrow (key.payload (& env))]
    (key.close-envelope env)
    (secret.bytes-length borrow)))

(define (main) : i64
  0)