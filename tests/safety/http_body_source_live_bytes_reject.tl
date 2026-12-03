(import stdlib.byte_buf as buf)
(import stdlib.net.http_body_source as body)
(import stdlib.net.http_types as http)

(define (main) : i64
  (let
    [data (buf.from-string "a")]
    (match (body.body-bytes
      (buf.as-bytes (& data))
      (body.default-source-limits)
      (http.HttpHeaderPublic))
      [(HttpBodySourceReady owner)
        (with ([live owner body.cleanup-body-source]) (set! data.len 0) 42)]
      [_ 0])))