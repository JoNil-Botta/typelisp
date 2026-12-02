(import stdlib.tls_schedule as schedule)

(define (bad [state : schedule.TlsApplication]) : schedule.TlsApplicationParts
  (schedule.close-application-parts (schedule.into-application-parts state))
  (schedule.into-application-parts state))