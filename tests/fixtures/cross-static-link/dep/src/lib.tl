(import stdlib.string)

(define (answer [text : (& str)]) : i64
  (+ 42 (string.index-of-byte text 0 (cast 46 : u8))))