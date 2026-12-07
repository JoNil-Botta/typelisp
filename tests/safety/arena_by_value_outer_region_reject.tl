;; #10616 control: only the active arena's values pass by value; a value of an
;; enclosing arena does not, even to a callee that only reads it.
(import stdlib.byte_buf)

(define (size [buf : byte_buf.ByteBuf]) : i64
  (byte_buf.len (& buf)))

(define (main) : i64
  (with-arena
    outer
    (let
      [buf : byte_buf.ByteBuf (byte_buf.push (byte_buf.new) (cast 7 : u8))]
      (with-arena inner (size buf)))))