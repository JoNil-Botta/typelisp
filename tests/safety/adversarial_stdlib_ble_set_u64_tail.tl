;; #7063 adversarial stdlib: byte_le set-u64! straddling the end traps before the store.
(import stdlib.byte_buf)
(import stdlib.byte_le)

(define (main) : i64
  (let
    [a (byte_buf.to-array (byte_buf.from-string "abcdefghij"))]
    (byte_le.set-u64! (&mut a) 3 -1)
    42))