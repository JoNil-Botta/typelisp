;; An :invalidate call must not destroy the active in-arena target.
(import stdlib.arena)
(import stdlib.string)

(define (kill [x : (arena.Arena r) (:invalidate r)]) : unit
  (arena.destroy-safe! x))

(define (main) : i64
  (let
    [a (arena.make)]
    (in-arena
      a
      (kill a)
      (string.string-length (& (string.int->string 123456789))))))