(import stdlib.clone)
(import stdlib.net.http_body_source as body)

(define (duplicate [owner : (& input (body.HttpBodySource input))]) : (body.HttpBodySource
    input)
  (clone.deep (deref owner)))

(define (main) : i64
  42)