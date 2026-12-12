;; Replacing a field that already holds a borrowed arena handle yields that loan (#11558).
(import stdlib.arena)

(defstruct Holder
  (a arena.Arena)
  (n i64))

(define saved : arena.Arena
  (arena.make))

(define (mk) : arena.Arena
  (arena.make))

(define (replace-old-borrowed [a : arena.Arena]) : unit
  (let
    [h (Holder (mk) 1)]
    (set! h.a a)
    (let
      [old (replace! h.a (mk))]
      (set! saved old))))

(define (main) : i64
  0)