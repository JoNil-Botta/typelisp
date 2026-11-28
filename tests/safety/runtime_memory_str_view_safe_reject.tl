;; The unchecked borrowed-view ABI carrier cannot be called from safe source.
(import stdlib.string)

(define (main) : i64
  (begin
    (string.tl_str_from_parts
      (unsafe
        (string-data "x"))
      1
      "x")
    0))