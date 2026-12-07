;; An arena may be destroyed after its in-arena extent ends.
(import stdlib.arena)
(import stdlib.string)

(define (kill [x : (arena.Arena r) (:invalidate r)]) : unit
  (arena.destroy-safe! x))

(define (main) : i64
  (let
    [a (arena.make)]
    [n : i64
      (in-arena a (string.string-length (& (string.int->string 123456789))))]
    (kill a)
    n))