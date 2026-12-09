;; An aggregate without a cleanup cannot own a FileHandle.
(import stdlib.io)

(defstruct Holder
  (handle io.FileHandle))

(define (main) : i64
  (match (io.file-open "c187-holder" (OpenRead))
    [(ErrIoFile _) 2]
    [(OkIoFile handle)
      (let
        [holder (Holder handle)]
        0)]))