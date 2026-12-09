;; A moved FileHandle cannot be used again: the handle is not copyable.
(import stdlib.io)

(define (consume [handle : io.FileHandle]) : i64
  (match (io.file-close handle)
    [(OkIoUnit) 0]
    [(ErrIoUnit _) 1]))

(define (main) : i64
  (match (io.file-open "c187-move" (OpenRead))
    [(ErrIoFile _) 2]
    [(OkIoFile handle)
      (let
        [moved handle]
        (consume moved)
        (consume handle))]))