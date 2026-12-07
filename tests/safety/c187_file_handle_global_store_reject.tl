;; A FileHandle cannot be stored into a global after initialization.
(import stdlib.io)

(define held : io.ResultIoFile
  (ErrIoFile (IoUnsupported "none")))

(define (main) : i64
  (set! held (io.file-open "c187-global" (OpenRead)))
  0)