;; Passing the owner by value transfers its obligation to the parameter, which
;; a function that does not discharge it leaves undischarged.
(define (close-fd [_fd : i64]) : unit
  unit)

(defstruct FileHandle
  (:cleanup cleanup-file-handle)
  (fd i64 (:cleanup close-fd)))

(define (open [fd : i64]) : FileHandle
  (FileHandle fd))

(define (read-fd [h : (& h FileHandle)]) : i64
  h.fd)

(define (keep [h : FileHandle]) : i64
  h.fd)

(define (f) : i64
  (let
    [h : FileHandle (open 1)]
    (keep h)))

(define (main) : i64
  0)