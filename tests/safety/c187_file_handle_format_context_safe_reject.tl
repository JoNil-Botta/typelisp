;; The format writer hook registers a token that only the format macro
;; unregisters, so safe code cannot call it directly.
(import stdlib.io)

(define (main) : i64
  (match (io.file-open "c187-context" (OpenRead))
    [(ErrIoFile _) 2]
    [(OkIoFile handle)
      (let
        [context (io.format-writer-context-FileHandle (& handle))]
        (io.file-close handle)
        context)]))