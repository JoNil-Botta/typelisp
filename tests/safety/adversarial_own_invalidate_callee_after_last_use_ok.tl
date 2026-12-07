;; An :invalidate call after the last use is accepted.
(import stdlib.arena)
(import stdlib.string)

(define (kill [x : (arena.Arena r) (:invalidate r)]) : unit
  (arena.destroy-safe! x))

(define (main) : i64
  (let
    [a (arena.make)]
    [t (in-arena a (string.int->string 12345))]
    [n : i64 (string.string-length (& t))]
    (kill a)
    n))