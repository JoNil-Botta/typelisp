;; #7063 adversarial stdlib: a ByteReader with a forged end past its bytes traps on read-u64.
(import stdlib.byte_buf)
(import stdlib.byte_reader)

(define (main) : i64
  (let
    [r : byte_reader.ByteReader
      (byte_reader.new (byte_buf.to-array (byte_buf.from-string "abc")) 1000)]
    (set! r.end 1000)
    (byte_reader.read-u64! (&mut r))))