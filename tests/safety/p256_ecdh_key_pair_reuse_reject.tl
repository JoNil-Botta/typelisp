(import stdlib.byte_buf as buf)
(import stdlib.crypto_p256_ecdh as ecdh)

(define (closed-share [pair : ecdh.KeyPair]) : i64
  (ecdh.close-key-pair pair)
  (buf.bytes-length (ecdh.public-share (& pair))))