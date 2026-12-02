(import stdlib.tls_record as record)

(define (forge [state : record.TlsReadEpoch]) : record.TlsRecordEvent
  (record.TlsRecordEvent state 22 0 (cast 0 : u64)))