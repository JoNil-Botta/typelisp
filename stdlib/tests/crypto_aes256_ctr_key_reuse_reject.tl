(import stdlib.byte_buf)
(import stdlib.crypto_aes256_ctr as ctr)
(import stdlib.crypto_secret as secret)

(define (main) : i64
  (let
    [key : secret.SecretFixed (secret.fixed-zero (secret.Secret32))]
    [empty : byte_buf.ByteBuf (byte_buf.new)]
    (ctr.close-result
      (ctr.decrypt
        key
        (secret.fixed-zero (secret.Secret16))
        (byte_buf.as-bytes (& empty))
        0
        ctr.never-cancelled))
    (secret.fixed-length (& key))))