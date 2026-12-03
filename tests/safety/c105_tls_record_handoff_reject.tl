(import stdlib.tls_record as record)
(import stdlib.tls_schedule as schedule)

(define (reinstall [borrowed-derivation : schedule.TlsTrafficKeys]) : record.TlsWriteResult
  (record.write-handshake-input
    (record.HandshakeInput borrowed-derivation)
    (record.max-inner-length)))