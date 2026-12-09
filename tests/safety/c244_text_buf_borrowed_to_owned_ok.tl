;; #10986: `to-owned` is the copy boundary of a sealed TextBufBorrowed; its
;; TextBuf no longer borrows the source and outlives it.
(import stdlib.string)
(import stdlib.text_buf)
(import stdlib.text_buf_borrowed as tbb)

(define (copy-out) : text_buf.TextBuf
  (let
    [src : String (string.copy "borrowed source text")]
    [buf : (tbb.TextBufBorrowed src)
      (tbb.append-owned
        (tbb.append-slice (tbb.empty-like (& src)) (& src) 0 8)
        "!")]
    (tbb.to-owned buf)))

(define (main) : i64
  (if (string.eq (text_buf.render (copy-out)) "borrowed!")
    42
    1))
