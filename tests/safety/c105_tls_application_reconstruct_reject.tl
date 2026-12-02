(import stdlib.crypto_hkdf_sha256 as hkdf)
(import stdlib.tls_schedule as schedule)

(define (bad
  [state : schedule.TlsApplication]
  [replacement : hkdf.HkdfSha256Okm]) : schedule.TlsApplication
  (match (schedule.into-application-parts state)
    [(TlsApplicationParts client server exporter)
      (hkdf.close-okm exporter)
      (schedule.TlsApplication server client replacement)]))