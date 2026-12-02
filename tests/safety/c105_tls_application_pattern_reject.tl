(import stdlib.tls_schedule as schedule)

(define (bad [state : schedule.TlsApplication]) : schedule.TlsApplicationParts
  (match state
    [(TlsApplication client server exporter)
      (schedule.TlsApplicationParts client server exporter)]))