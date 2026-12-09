;; The registry token inside a FileHandle is not readable outside stdlib/io.
(import stdlib.io)

(define (main) : i64
  (match (io.file-open "c187-token" (OpenRead))
    [(ErrIoFile _) 2]
    [(OkIoFile handle)
      (let
        [token handle.token]
        (io.file-close handle)
        token)]))