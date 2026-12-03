(import stdlib.tls_record as record)

(define (resume [update : record.TlsPeerKeyUpdate]) : record.TlsReadEpoch
  (record.continue-read update))