(import stdlib.clone)
(import stdlib.tls_schedule as schedule)

(define (bad [traffic : schedule.TlsApplicationTraffic]) : schedule.TlsApplicationTraffic
  (clone.deep traffic))