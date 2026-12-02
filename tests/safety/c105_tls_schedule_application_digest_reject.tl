(import stdlib.crypto_hkdf_sha256 as hkdf)
(import stdlib.crypto_sha256 as sha)
(import stdlib.tls_schedule as schedule)

(define (bad
  [prk : (& prk hkdf.HkdfSha256Prk)]
  [digest : (& digest sha.Sha256Digest)]) : unit
  (match (schedule.application-traffic prk digest)
    [(OkApplication owner) (schedule.close-application owner)]
    [(ErrApplication _) unit]))