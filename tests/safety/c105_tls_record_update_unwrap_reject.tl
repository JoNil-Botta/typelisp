(import stdlib.tls_record as record)

(define (old-epoch [input : record.PeerUpdateInput]) : record.TlsReadEpoch
  (record.continue-read input.update.event))