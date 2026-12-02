(import stdlib.tls_record as record)
(import stdlib.net.tls_wire as wire)

(define (rotate
  [event : record.TlsPeerKeyUpdate]
  [other : (& record.TlsPeerKeyUpdate)]) : record.TlsAcceptUpdateResult
  (record.accept-key-update-input
    (record.PeerUpdateInput event)
    (wire.TlsCodeOk (record.update-request other))))