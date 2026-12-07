;; #10616 control: an arena-owned ByteBuf may pass by value to a plain
;; parameter, but not to a callee that stores it into a global.
(import stdlib.byte_buf)

(define kept : byte_buf.ByteBuf
  (byte_buf.new))

(define (keep [buf : byte_buf.ByteBuf]) : i64
  (set! kept buf)
  0)

(define (main) : i64
  (with-arena r (keep (byte_buf.push (byte_buf.new) (cast 7 : u8)))))