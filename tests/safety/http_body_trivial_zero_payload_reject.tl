(import stdlib.net.http_body_source as body)
(import stdlib.net.http_types as http)

(define (main) : i64
  (let
    [plan (http.HttpRequestPlanFixed 1)]
    [descriptor
      (body.body-descriptor
        (& plan)
        (body.default-source-limits)
        (http.HttpHeaderPublic))]
    [_forged (body.HttpBodyTrivialZero descriptor)]
    42))