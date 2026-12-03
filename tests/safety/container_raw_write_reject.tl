;; Only a store into storage that a container's own cleanup releases takes an
;; owner over; a raw pointer write to arbitrary memory loses it (#6947).
(define (record [_n : i64]) : unit
  unit)

(defstruct Token
  (:cleanup cleanup-token)
  (n i64 (:cleanup record)))

(define (stash [slot : (MutPtr Token)] [token : Token]) : unit
  (unsafe
    (ptr-write! slot token)))

(define (main) : i64
  0)