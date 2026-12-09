;: Part lengths max + max + 2 wrap to exactly zero, which unchecked concat3
;: returned as "". The oversized parts are headers only: concat3 reads their
;: lengths and traps before allocation or copy.
(import stdlib.string)

(define (main) : i64
  (let
    [seed : String "x"]
    [huge-a : String
      (unsafe
        (string-from-bytes (string-data seed) 9223372036854775807))]
    [huge-b : String
      (unsafe
        (string-from-bytes (string-data seed) 9223372036854775807))]
    [joined : String (string.concat3 huge-a huge-b "yz")]
    (string.string-length (& joined))))