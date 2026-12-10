;; Adversarial check: invalidating an arena while a value allocated in it is used later.
(import stdlib.arena)
(import stdlib.string)

(define (end-arena [a : (arena.Arena r) (:invalidate r)]) : unit
  (arena.destroy-safe! a))

(define (main) : i64
  (let
    [a (arena.make)]
    [s : String (in-arena a (string.append "hello-" "world"))]
    (end-arena a)
    (string.string-length (& s))))