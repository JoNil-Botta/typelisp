(import stdlib.tls_record as record)

(define (forge [epoch : record.RecordEpoch]) : record.TlsWriteEpoch
  (record.TlsWriteEpoch epoch (cast 0 : u64)))