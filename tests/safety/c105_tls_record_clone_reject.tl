(import stdlib.clone)
(import stdlib.tls_record as record)

(define (duplicate [writer : record.TlsWriteEpoch]) : record.TlsWriteEpoch
  (clone.deep writer))