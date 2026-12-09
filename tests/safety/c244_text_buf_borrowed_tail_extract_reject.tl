;; #10986: safe code cannot match a TextBufBorrowed chunk list to pull out its
;; String tail, a view into the borrowed source that would outlive it.
(import stdlib.string)
(import stdlib.text_buf_borrowed as tbb)

(define (leak-tail) : String
  (let
    [src : String (string.copy "borrowed source text")]
    [buf : (tbb.TextBufBorrowed src) (tbb.single (& src))]
    (match buf
      [(tbb.TextBufBorrowed (tbb.TextBufBorrowedChunkInline _ tail _) _) tail]
      [_ ""])))

(define (main) : i64
  (string-length (leak-tail)))
