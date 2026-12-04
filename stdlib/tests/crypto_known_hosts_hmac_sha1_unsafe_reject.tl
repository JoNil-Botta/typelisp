;; The raw-pointer evaluation core cannot be reached from safe code.
(import stdlib.crypto_known_hosts_hmac_sha1 as hashed)

(define (main) : i64
  (match (hashed.evaluate-pointer
    (ptr-null : (Ptr u8))
    (ptr-null : (Ptr u8))
    (ptr-null : (Ptr u8))
    0)
    [(KnownHostsHashMatch true) 42]
    [_ 1]))