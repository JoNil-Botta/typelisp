(import stdlib.io)
(import stdlib.tls_record as record)

(define (display [writer : (& writer record.TlsWriteEpoch)]) : unit
  (io.println "{}" (deref writer)))