;; Constructor argument field identity preserves nested borrowed fields (#11558).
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

(define (ctor-borrowed [a : arena.Arena]) : unit
  (let
    [h (Holder a 1)]
    [t (Table (mk) h)]
    (set! saved t.item.a)))

(define (main) : i64
  0)