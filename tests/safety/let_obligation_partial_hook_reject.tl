;; A struct whose cleanup also releases a raw handle is discharged only whole:
;; moving its owned field out leaves it only partly discharged (#6947).
(define (close-fd [_fd : i64]) : unit
  unit)

(defstruct FileHandle
  (:cleanup cleanup-file-handle)
  (fd i64 (:cleanup close-fd)))

(defstruct Pair
  (:cleanup cleanup-pair)
  (a FileHandle (:owned))
  (fd i64 (:cleanup close-fd)))

(define (f) : i64
  (let
    [p : Pair (Pair (FileHandle 1) 2)]
    (begin
      (cleanup-file-handle p.a)
      0)))

(define (main) : i64
  (f))