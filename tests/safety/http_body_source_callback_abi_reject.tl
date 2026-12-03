(import stdlib.net.http_body_source as body)
(import stdlib.net.http_types as http)

(define (bad-fill [_context : i64] [_out : (& bytes)]) : body.HttpBodyProducerFill
  (body.HttpBodyEndReady))

(define (finish [_context : i64]) : body.HttpBodyProducerFinish
  (body.HttpBodyFinalizeFailure (cast 0 : u16)))

(define (close [_context : i64]) : u16
  (cast 0 : u16))

(define (main) : i64
  (let
    [plan (http.HttpRequestPlanFixed 1)]
    (body.cleanup-body-source-new
      (unsafe
        (body.body-custom
          (body.body-descriptor
            (& plan)
            (body.default-source-limits)
            (http.HttpHeaderPublic))
          0
          bad-fill
          finish
          close)))
    42))