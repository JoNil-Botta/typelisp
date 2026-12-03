(import stdlib.net.http_body_source as body)
(import stdlib.net.http_types as http)

(defstruct Retained
  (:lifetimes input)
  (scratch (&mut input bytes)))

(define (retain-fill [_context : i64] [output : (&mut output bytes)]) : body.HttpBodyProducerFill
  (let
    [_retained : (Retained static) (Retained output)]
    (body.HttpBodyEndReady)))

(define (finish [_context : i64]) : body.HttpBodyProducerFinish
  (body.HttpBodyProducerTrailers (http.headers-empty)))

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
          retain-fill
          finish
          close)))
    42))