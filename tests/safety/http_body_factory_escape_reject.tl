(import stdlib.byte_buf as buf)
(import stdlib.net.http_body_source as body)
(import stdlib.net.http_types as http)

(define (escape [anchor : (& input bytes)]) : (body.HttpBodyFactoryNew input)
  (let
    [local (buf.from-string "a")]
    (body.body-bytes-factory
      (buf.as-bytes (& local))
      (body.default-source-limits)
      (http.HttpHeaderPublic)
      2)))

(define (main) : i64
  42)