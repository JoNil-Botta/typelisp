;; #7063 adversarial stdlib: byte_le read-u64 with fewer than 8 bytes left traps.
(import stdlib.byte_buf)
(import stdlib.byte_le)

(define (main) : i64
  (byte_le.read-u64 (& (byte_buf.to-array (byte_buf.from-string "abcdefg"))) 0))