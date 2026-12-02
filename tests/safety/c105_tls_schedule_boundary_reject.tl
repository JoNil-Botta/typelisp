(import stdlib.crypto_secret as secret)
(import stdlib.crypto_sha256 as sha)
(import stdlib.tls_schedule as schedule)

(define (bad
  [shared : (& shared secret.SecretBytes)]
  [digest : sha.Sha256Digest]) : schedule.TlsHandshakeResult
  (unsafe
    (schedule.start-handshake shared digest)))