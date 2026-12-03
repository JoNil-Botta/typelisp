(import stdlib.tls_record as record)

(define (forge [event : record.TlsRecordEvent]) : record.TlsPeerKeyUpdate
  (record.TlsPeerKeyUpdate event 1))