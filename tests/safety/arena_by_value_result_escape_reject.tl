;; #10616 control: a call that receives an arena-owned ByteBuf by value
;; returns it tagged with the arena, so it cannot leave the with-arena.
(import stdlib.byte_buf)

(define (main) : i64
  (let
    [buf : byte_buf.ByteBuf
      (with-arena r (byte_buf.push (byte_buf.new) (cast 7 : u8)))]
    (byte_buf.len (& buf))))