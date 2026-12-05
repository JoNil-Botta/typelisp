;: The builder's `len + additional` is checked before growth or mutation.
(import stdlib.byte_buf_core)

(define (main) : i64
  (let
    [buf : byte_buf_core.ByteBufBuilder (byte_buf_core.byte-buf-builder-new)]
    (byte_buf_core.byte-buf-builder-push (&mut buf) 7)
    (byte_buf_core.byte-buf-builder-reserve (&mut buf) 9223372036854775807)
    (byte_buf_core.byte-buf-builder-capacity (& buf))))