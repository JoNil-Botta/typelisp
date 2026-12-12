;; Copying an aggregate preserves the loan on its borrowed field (#11558).
(import stdlib.arena)

(defstruct Holder
  (a arena.Arena)
  (n i64))

(defstruct Table
  (home arena.Arena)
  (item Holder))

(define saved : arena.Arena
  (arena.make))

(define (mk) : arena.Arena
  (arena.make))

(define (copy-borrowed [a : arena.Arena]) : unit
  (let
    [t1 (Table a (Holder (mk) 1))]
    [t2 t1]
    (set! saved t2.home)))

(define (main) : i64
  0)