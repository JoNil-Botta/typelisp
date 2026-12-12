;; A resource passed to its cleanup still carries the borrowed handle.
(import stdlib.arena)

(defstruct Holder
  (a arena.Arena))

(define saved : arena.Arena
  (arena.make))

(define (finish [holder : Holder]) : unit
  (set! saved holder.a))

(define (wrap [a : arena.Arena]) : Holder
  (Holder a))

(define (main) : i64
  (let
    [owner (arena.make)]
    (with ([holder (wrap owner) finish]) 1)))