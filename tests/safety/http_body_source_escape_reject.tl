(import stdlib.byte_buf as buf)
(import stdlib.net.http_body_source as body)
(import stdlib.net.http_types as http)

(define (escape [anchor : (& input bytes)]) : (body.HttpBodySourceNew input)
  (let
    [local (buf.from-string "a")]
    (body.body-bytes
      (buf.as-bytes (& local))
      (body.default-source-limits)
      (http.HttpHeaderPublic))))

(define (main) : i64
  42)