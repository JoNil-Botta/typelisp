(import stdlib.tls_record as record)

(define (rotate
  [event : record.TlsRecordEvent]
  [other : (& record.TlsRecordEvent)]) : record.TlsAcceptUpdateResult
  (record.accept-key-update-input
    (record.EventInput event)
    (record.event-key-update other)))