;: string.append sums its two lengths unchecked. Lengths max + 1 wrap to
;: INT64_MIN, which tl_alloc's size rounding does not carry, so the request
;: reaches the OS page allocator, fails there, and aborts before any write.
(import stdlib.string)

(define (main) : i64
  (let
    [seed : String "x"]
    [huge : String
      (unsafe
        (string-from-bytes (string-data seed) 9223372036854775807))]
    [joined : String (string.append (& huge) (& seed))]
    (string.string-length (& joined))))