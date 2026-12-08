;; `ffi.cbytes` traps on an interior NUL instead of handing C a NULL pointer.
(import stdlib.byte_buf)
(import stdlib.ffi)

(define (main) : i64
  (let
    [text : String (ffi.test-string-with-nul)]
    (if (ptr-null? (ffi.cbytes (byte_buf.str-as-bytes (& text))))
      3
      0)))