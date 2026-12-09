;; #10883, #10986: safe code cannot forge a near-overflow TextBufBorrowed
;; length for `append-buffer`; the chunk list is sealed (its runtime overflow check
;; stays as a backstop).
(import stdlib.string)
(import stdlib.text_buf_borrowed as tbb)

(define (main) : i64
  (let
    [src : String (string.copy "abc")]
    [near : (tbb.TextBufBorrowed src)
      (tbb.TextBufBorrowed
        (tbb.text-buf-borrowed-empty-chunks (& src))
        9223372036854775807)]
    (tbb.length (& (tbb.append-buffer near (tbb.single (& src)))))))