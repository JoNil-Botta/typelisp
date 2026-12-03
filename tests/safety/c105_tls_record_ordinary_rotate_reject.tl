(import stdlib.tls_record as record)

(define (rotate [event : record.TlsRecordEvent]) : record.TlsAcceptUpdateResult
  (record.accept-key-update event))