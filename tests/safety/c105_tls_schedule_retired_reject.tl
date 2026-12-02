(import stdlib.tls_schedule as schedule)

(define (bad [traffic : schedule.TlsApplicationTraffic]) : schedule.TlsKeysResult
  (schedule.close-update-result (schedule.update-traffic traffic))
  (schedule.application-keys (& traffic)))