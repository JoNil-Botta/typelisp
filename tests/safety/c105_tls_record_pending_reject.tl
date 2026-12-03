(import stdlib.tls_record as record)

(define (protect-while-pending
  [state : record.TlsWriteEpoch]
  [encoded : (& bytes)]) : record.TlsProtectResult
  (let
    [pending : record.TlsBeginUpdateResult
      (record.begin-key-update state encoded 0 false)]
    (record.close-begin-update-result pending)
    (record.protect! (&mut state) 23 encoded 0)))