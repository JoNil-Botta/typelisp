(import stdlib.byte_buf as bb)
(import stdlib.format as fmt)

(define (main) : i64
  (let
    [plan
      (let
        [buf (bb.from-string "aZz")]
        [range (bb.bytes-slice-view (bb.as-bytes buf) 1 2)]
        (fmt.args
          "{count}/{range:?}"
          (fmt.named count 2)
          (fmt.named range range)))]
    (fmt.format plan)
    42))