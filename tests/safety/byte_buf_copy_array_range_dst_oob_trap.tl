;: A destination range past the end of the destination array traps before
;: copying.
(import stdlib.byte_buf_core as core)

(define (main) : i64
  (let
    [src : (__tl_dyn-array u8) (__tl_make-array u8 16)]
    [dst : (__tl_dyn-array u8) (__tl_make-array u8 8)]
    (core.byte-buf-builder-copy-array-range-into (&mut dst) 1 (& src) 0 8)
    0))