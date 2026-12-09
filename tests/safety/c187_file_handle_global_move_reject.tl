;; A global FileHandle cannot be moved out, so it cannot be closed twice.
(import stdlib.io)

(define held : io.FileHandle
  (match (io.file-open "c187-global" (OpenRead))
    [(OkIoFile handle) handle]
    [(ErrIoFile _) (io.panic "open")]))

(define (shut) : unit
  (io.file-close held)
  unit)

(define (main) : i64
  (shut)
  (shut)
  0)