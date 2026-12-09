;; The format writer hook registers a token that only the format macro
;; unregisters, so safe code cannot call it directly.
(import stdlib.io)

(define (main) : i64
  (match (io.file-open "c187-register" (OpenRead))
    [(ErrIoFile _) 2]
    [(OkIoFile handle)
      (let
        [registered (io.format-writer-register-FileHandle (& handle))]
        (io.file-close handle)
        registered)]))