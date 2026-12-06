;: Appending to a TextBuf whose length is already i64 max traps before the
;: chunk is committed to the shared store.
(import stdlib.text_buf)

(define (main) : i64
  (let
    [buf : text_buf.TextBuf
      (text_buf.TextBuf (text_buf.text-buf-empty-chunks) 9223372036854775807)]
    (text_buf.length (& (text_buf.append buf "x")))))