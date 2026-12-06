;; A FileHandle closes at most once.
(import stdlib.io)

(define (main) : i64
  (match (io.file-open "c187-double" (OpenRead))
    [(ErrIoFile _) 2]
    [(OkIoFile handle)
      (io.file-close handle)
      (match (io.file-close handle)
        [(OkIoUnit) 0]
        [(ErrIoUnit _) 1])]))