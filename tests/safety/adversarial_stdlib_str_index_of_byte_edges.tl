;; #7063 adversarial stdlib: index-of-byte at negative, end and i64 extreme starts.
(import stdlib.string)

(define (main) : i64
  (+
    (string.index-of-byte "hello" -1 (cast 104 : u8))
    (string.index-of-byte "hello" 5 (cast 104 : u8))
    (string.index-of-byte "hello" 9223372036854775807 (cast 104 : u8))
    (string.index-of-byte "hello" -9223372036854775808 (cast 104 : u8))
    (string.index-of-byte "hello" 4 (cast 111 : u8))
    42))