;; #10948: a dense chunk count larger than its store's slots traps before the
;; store prefix is copied.
(import stdlib.text_buf)

(define (main) : i64
  (let
    [b : text_buf.TextBuf
      (text_buf.append (text_buf.append (text_buf.empty) "aaaa") "bbbb")]
    [_b2 : text_buf.TextBuf
      (text_buf.append (text_buf.append (text_buf.empty) "SECRET") "zz")]
    (match b.chunks
      [(text_buf.TextBufChunkDense store _)
        (let
          [g : text_buf.TextBuf
            (text_buf.append
              (text_buf.TextBuf (text_buf.TextBufChunkDense store 60) 8)
              "cc")]
          [c : text_buf.TextBuf (text_buf.clone-text-buf (& g))]
          (text_buf.length (& c)))]
      [_ 1])))