(import stdlib.byte_buf)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_types as http)

(define (main) : i64
  (let
    [wire : byte_buf.ByteBuf (byte_buf.from-string "hello")]
    (match (body.body-decoder-new
      (http.HttpResponsePlanFixed 5)
      (body.HttpBodyPlainTransport)
      (body.default-body-decode-limits))
      [(HttpBodyDecoderNewOk decoder)
        (let
          [fed : (body.HttpBodyFeed wire)
            (body.body-decoder-feed
              decoder
              (let
                [input : (& wire bytes) (byte_buf.as-bytes (& wire))]
                (set!
                  input
                  (byte_buf.bytes-slice-view (byte_buf.as-bytes (& wire)) 0 5))
                input))]
          (match fed.step
            [(HttpBodyData data-step)
              (let
                [view (body.body-data-view (& data-step))]
                (set! wire (byte_buf.clear wire))
                (byte_buf.bytes-length view))]
            [_ 0]))]
      [_ 0])))