(import stdlib.tls_record as record)

(define (resume [state : record.TlsReadEpoch] [frame : (& bytes)]) : record.TlsUnprotectResult
  (record.close-read state)
  (record.unprotect state frame))