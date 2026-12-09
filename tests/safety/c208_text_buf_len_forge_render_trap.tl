;; #10883: a TextBuf length smaller than its chunks' text traps in `render`
;; before any byte is written before the rendered buffer.
(import stdlib.text_buf)

(define (main) : i64
  (let
    [b : text_buf.TextBuf
      (text_buf.TextBuf
        (text_buf.chunk-cons "hello" (text_buf.text-buf-empty-chunks))
        1)]
    (string-length (text_buf.render b))))