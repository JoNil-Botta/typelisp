;: A negative byte count traps instead of copying.
(import stdlib.byte_buf_core as core)

(define (main) : i64
  (let
    [src : (__tl_dyn-array u8) (__tl_make-array u8 8)]
    [dst : (__tl_dyn-array u8) (__tl_make-array u8 8)]
    (core.byte-buf-builder-copy-array-range-into (&mut dst) 4 (& src) 4 -1)
    0))