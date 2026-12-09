;; #10883: a TextBuf length larger than its chunks' text traps in `render`
;; instead of returning bytes the chunks never wrote.
(import stdlib.text_buf)

(define (main) : i64
  (let
    [b : text_buf.TextBuf
      (text_buf.TextBuf
        (text_buf.chunk-cons "hello" (text_buf.text-buf-empty-chunks))
        64)]
    (string-length (text_buf.render b))))