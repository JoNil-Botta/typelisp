;; #10883: a TextBufBorrowed `append-owned` whose length sum overflows traps before
;; the chunk is committed.
(import stdlib.string)
(import stdlib.text_buf_borrowed as tbb)

(define (main) : i64
  (let
    [src : String (string.copy "abc")]
    [near : (tbb.TextBufBorrowed src)
      (tbb.TextBufBorrowed
        (tbb.text-buf-borrowed-empty-chunks (& src))
        9223372036854775807)]
    (tbb.length (& (tbb.append-owned near (string.copy src))))))