;; file-close consumes its handle, so a later read cannot name it.
(import stdlib.io)

(define (main) : i64
  (match (io.file-open "c187-close" (OpenRead))
    [(ErrIoFile _) 2]
    [(OkIoFile handle)
      (io.file-close handle)
      (match (io.file-read-chunk (& handle) 1)
        [(OkIoRead _) 0]
        [(ErrIoRead _) 1])]))