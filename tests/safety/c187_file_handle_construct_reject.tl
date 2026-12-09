;; Code outside stdlib/io cannot forge a FileHandle from an integer.
(import stdlib.io)

(define (main) : i64
  (match (io.file-close (io.FileHandle 1025))
    [(OkIoUnit) 0]
    [(ErrIoUnit _) 1]))