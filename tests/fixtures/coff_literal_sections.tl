(extern (observe-string [data : (Ptr u8)]) : i64)
(extern (observe-float) : f64)

(define (main) : i64
  (let
    [text : String "c92-live-string"]
    (if (> (observe-float) 1.25)
      (unsafe
        (observe-string (string-data text)))
      0)))