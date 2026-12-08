;; #7063 adversarial stdlib: ByteReader skip! overflowing the offset makes the next read fail, not read.
(import stdlib.byte_buf)
(import stdlib.byte_reader)

(define (main) : i64
  (let
    [r : byte_reader.ByteReader
      (byte_reader.new
        (byte_buf.to-array (byte_buf.from-string "abcdefghij"))
        1000)]
    (byte_reader.skip! (&mut r) 9223372036854775807)
    (byte_reader.skip! (&mut r) 9223372036854775807)
    (+ 42 (byte_reader.read-u8! (&mut r)))))