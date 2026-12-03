;; A parameter's obligation must be discharged on every normal path.
(define (record [_n : i64]) : unit
  unit)

(defstruct Token
  (:cleanup cleanup-token)
  (n i64 (:cleanup record)))

(define (maybe-clean [t : Token] [clean? : bool]) : i64
  (if clean?
    (begin
      (cleanup-token t)
      1)
    0))

(define (main) : i64
  0)