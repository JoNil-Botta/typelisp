(import stdlib.net.http_body_source as body)

(define (rebind
  [token : body.HttpBodyReplayToken]
  [replacement : (body.HttpBodyDescriptor input)]) : (body.HttpBodyReplayPolicy
    input)
  (body.HttpBodyReplayPolicy token replacement))

(define (main) : i64
  42)