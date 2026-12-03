(import stdlib.byte_buf as buf)

(define (retain [input : (& r bytes)]) : (-> i64)
  (lambda () : i64
    (buf.bytes-length input)))

(define (main) : i64
  42)