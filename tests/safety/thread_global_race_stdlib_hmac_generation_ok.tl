;; `stdlib.crypto_hmac_sha256/hmac-generation` is an atomic owner stamp, so safe
;; spawned tasks may construct HMAC states concurrently. Eight workers start
;; together, each authenticates RFC 4231 case 2 repeatedly, and all must get
;; the exact tag.
(import stdlib.atomic)
(import stdlib.byte_buf as buf)
(import stdlib.crypto_hmac_sha256 as hmac)
(import stdlib.crypto_secret as secret)
(import stdlib.string)
(import stdlib.iterator)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define ready : atomic.AtomicI64Buffer
  (atomic.i64-buffer 1))

(define (worker) : i64
  (atomic.atomic-i64-add! (& ready) 0 1)
  (while (< (atomic.atomic-i64-load (& ready) 0) 8)
    unit)
  (let
    [key-text : String "Jefe"]
    [message-text : String "what do ya want for nothing?"]
    [expected : String
      "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"]
    [ok : i64 0]
    (match (secret.bytes-from-bytes (buf.str-as-bytes (& key-text)) 4)
      [(SecretBytesOk key)
        (for [_ (iterator.range 0 32)]
          (match (hmac.authenticate
            (& key)
            (buf.str-as-bytes (& message-text))
            (hmac.default-limits))
            [(HmacSha256TagOk tag)
              (let
                [actual : String (hmac.to-hex (& tag))]
                (when (string.eq (& actual) (& expected)) (+= ok 1)))]
            [(HmacSha256TagErr _) unit]))
        (secret.close-bytes key)]
      [(SecretBytesErr _) unit])
    ok))

;; Spawn `n` workers that stay live together, then join them all.
(define (fan [n : i64]) : i64
  (if (= n 0)
    0
    (match (ti.spawn
      (lambda () : i64
        (worker)))
      [(ti.I64SpawnOk h)
        (let
          [rest : i64 (fan (- n 1))]
          (+ rest (ti.join-value-or (ti.join h) 0)))]
      [(ti.I64SpawnErr _) 0])))

(define (main) : i64
  (if (= (fan 8) 256)
    42
    1))