(import stdlib.io)
(import stdlib.tls_schedule as schedule)

(define (bad [traffic : (& traffic schedule.TlsApplicationTraffic)]) : unit
  (io.println "{}" (deref traffic)))