(import stdlib.io)
(import stdlib.net.http_body_source as body)

(define (format-trailers [trailers : body.HttpBodyTrailers]) : unit
  (io.println "{}" trailers))

(define (main) : i64
  42)