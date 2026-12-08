;; #7063 adversarial stdlib: ByteBufBuilder append into a swapped smaller backing array traps.
(import stdlib.byte_buf)
(import stdlib.byte_buf_core)

(define (main) : i64
  (let
    [b : byte_buf_core.ByteBufBuilder
      (byte_buf_core.byte-buf-builder-with-capacity 64)]
    (set! b.len 60)
    (set! b.slots (byte_buf.to-array (byte_buf.with-capacity 2)))
    (byte_buf_core.byte-buf-builder-len
      (&
        (begin
          (byte_buf_core.byte-buf-builder-append-string (&mut b) "hello")
          b)))))