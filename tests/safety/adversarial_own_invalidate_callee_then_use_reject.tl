;; A callee with (:invalidate r) ends the caller's values from that arena.
(import stdlib.arena)
(import stdlib.string)

(define (kill [x : (arena.Arena r) (:invalidate r)]) : unit
  (arena.destroy-safe! x))

(define (main) : i64
  (let
    [a (arena.make)]
    [t (in-arena a (string.int->string 12345))]
    (kill a)
    (string.string-length (& t))))