(import stdlib.tls_schedule as schedule)

(define (bad [parts : schedule.TlsApplicationParts]) : schedule.TlsApplication
  (match parts
    [(TlsApplicationParts client server exporter)
      (schedule.TlsApplication client server exporter)]))