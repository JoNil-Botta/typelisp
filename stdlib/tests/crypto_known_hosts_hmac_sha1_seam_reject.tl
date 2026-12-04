;; The RFC 2202 arbitrary-message seam exists only in test builds.
(import stdlib.byte_buf)
(import stdlib.crypto_known_hosts_hmac_sha1 as hashed)
(import stdlib.crypto_secret as secret)

(define (main) : i64
  (let
    [message : byte_buf.ByteBuf (byte_buf.new)]
    (with
      ([key (secret.fixed-zero (secret.Secret20)) secret.close-fixed]
        [expected (secret.fixed-zero (secret.Secret20)) secret.close-fixed])
      (match (hashed.test-message-matches
        (& key)
        (byte_buf.as-bytes (& message))
        (& expected))
        [(KnownHostsHashMatch true) 42]
        [_ 1]))))