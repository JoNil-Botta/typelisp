;; format.write! cannot target a FileHandle after file-close consumed it.
(import stdlib.format)
(import stdlib.io)

(define (main) : i64
  (match (io.file-open "c187-format" (OpenWriteTruncate))
    [(ErrIoFile _) 2]
    [(OkIoFile handle)
      (io.file-close handle)
      (format.write! handle "late {}" (cast 1 : i64))
      0]))