;; A negative count passed to `ffi.c-bytes-copy-bytes!` traps before any write.
(import stdlib.byte_buf)
(import stdlib.ffi)

(define (main) : i64
  (let
    [text : String "abc"]
    [storage : (__tl_dyn-array u8) (__tl_make-array u8 4)]
    [dst : (MutPtr u8)
      (unsafe
        (__tl_array-data storage))]
    (unsafe
      (ffi.c-bytes-copy-bytes! (byte_buf.str-as-bytes (& text)) dst -1))
    3))