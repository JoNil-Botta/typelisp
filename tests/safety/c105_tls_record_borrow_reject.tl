(import stdlib.byte_buf as buf)
(import stdlib.tls_record as record)

(define (retain-old-content [input : record.EventInput]) : i64
  (let
    [content : (& input bytes) (record.event-content (& input.event))]
    [reader : record.TlsReadEpoch (record.continue-read input.event)]
    (record.close-read reader)
    (buf.bytes-length content)))