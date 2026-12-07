;; Destroying one of two arenas ends only its own values.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [a (arena.make)]
    [b (arena.make)]
    [ta (in-arena a (string.int->string 111))]
    [tb (in-arena b (string.int->string 2222))]
    (arena.destroy-safe! a)
    (+ (string.string-length (& tb)) (string.string-length (& ta)))))