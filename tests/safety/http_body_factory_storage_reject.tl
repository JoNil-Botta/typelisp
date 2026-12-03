(import stdlib.net.http_body_source as body)

(defstruct OrdinaryStorage
  (:lifetimes input)
  (owner (body.HttpBodyFactory input)))

(define (main) : i64
  42)