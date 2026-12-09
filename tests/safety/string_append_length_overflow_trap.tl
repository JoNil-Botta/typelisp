;: string.append sums its two lengths unchecked. Lengths max + max wrap to -2,
;: and tl_alloc's size rounding (+7) carries out, so it aborts before any
;: write. The oversized parts are headers only: append traps before copying.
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
    [joined : String (string.append (& huge-a) (& huge-b))]
    (string.string-length (& joined))))