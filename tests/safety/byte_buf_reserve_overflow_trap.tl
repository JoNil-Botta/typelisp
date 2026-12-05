;: Reserving past the largest representable size traps before growth instead
;: of wrapping `len + additional` and returning an unchanged buffer.
(import stdlib.byte_buf)

(define (main) : i64
  (let
    [buf : byte_buf.ByteBuf (byte_buf.push (byte_buf.new) 7)]
    [grown : byte_buf.ByteBuf (byte_buf.reserve buf 9223372036854775807)]
    (byte_buf.capacity (& grown))))