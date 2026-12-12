;; A loop-carried borrowed arena handle cannot escape on a later iteration (#11558).
(import stdlib.arena)

(defstruct Holder
  (a arena.Arena)
  (n i64))

(define saved : arena.Arena
  (arena.make))

(define (mk) : arena.Arena
  (arena.make))

(define (loop-stash [a : arena.Arena] [n : i64]) : unit
  (let
    [copy : arena.Arena a]
    [h (Holder (mk) 1)]
    [i : i64 0]
    (while (< i n)
      (set! saved h.a)
      (set! h.a copy)
      (set! i (+ i 1)))))

(define (main) : i64
  0)