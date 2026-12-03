(import stdlib.crypto_x25519 as x)
(import stdlib.crypto_secret as s)

(define (again [shared : x.SharedSecret] [sink : (&mut s.SecretBytes)]) : s.SecretStatus
  (match (x.write-secret! shared sink 0)
    [(SecretErr e) (s.SecretErr e)]
    [(SecretOk) (x.write-secret! shared sink 32)]))

(define (main) : i64
  0)