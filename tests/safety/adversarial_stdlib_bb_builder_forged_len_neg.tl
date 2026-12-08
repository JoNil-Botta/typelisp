;; #7063 adversarial stdlib: ByteBufBuilder append with a negative forged len traps.
(import stdlib.byte_buf_core)

(define (main) : i64
  (let
    [b : byte_buf_core.ByteBufBuilder
      (byte_buf_core.byte-buf-builder-with-capacity 4)]
    (set! b.len -100)
    (byte_buf_core.byte-buf-builder-len
      (&
        (begin
          (byte_buf_core.byte-buf-builder-append-string (&mut b) "hello")
          b)))))