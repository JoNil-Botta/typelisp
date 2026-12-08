;; #7063 adversarial stdlib: for over a ByteBuf with a forged len traps.
(import stdlib.byte_buf)

(define (main) : i64
  (let
    [b : byte_buf.ByteBuf (byte_buf.with-capacity 4)]
    [s : i64 0]
    (set! b.len 100)
    (for [x (& b)]
      (set! s (+ s (cast (deref x) : i64))))
    s))