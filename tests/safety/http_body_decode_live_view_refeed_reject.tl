(import stdlib.byte_buf)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_types as http)

(define (main) : i64
  (let
    [wire : byte_buf.ByteBuf (byte_buf.from-string "hello")]
    [input : (& wire bytes) (byte_buf.as-bytes (& wire))]
    (match (body.body-decoder-new
      (http.HttpResponsePlanFixed 5)
      (body.HttpBodyPlainTransport)
      (body.HttpBodyDecodeLimits 1 (body.HttpBodyTotalUnlimited) 0))
      [(HttpBodyDecoderNewOk decoder)
        (match (body.body-decoder-feed decoder input).step
          [(HttpBodyData data-step)
            (let
              [view (body.body-data-view (& data-step))]
              [again : (body.HttpBodyFeed wire)
                (body.body-decoder-feed
                  (body.body-data-resume data-step)
                  (byte_buf.bytes-slice-view input 1 4))]
              (+ again.consumed (byte_buf.bytes-length view)))]
          [_ 0])]
      [_ 0])))