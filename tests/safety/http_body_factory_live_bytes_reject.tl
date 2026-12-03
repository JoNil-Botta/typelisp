(import stdlib.byte_buf as buf)
(import stdlib.net.http_body_source as body)
(import stdlib.net.http_types as http)

(define (main) : i64
  (let
    [data (buf.from-string "a")]
    (match (body.body-bytes-factory
      (buf.as-bytes (& data))
      (body.default-source-limits)
      (http.HttpHeaderPublic)
      2)
      [(HttpBodyFactoryReady owner _)
        (with ([live owner body.cleanup-body-factory]) (set! data.len 0) 42)]
      [_ 0])))