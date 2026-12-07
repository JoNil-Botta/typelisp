;; A struct holding a reference to an arena value ends with the arena.
(import stdlib.arena)
(import stdlib.string)

(defstruct View
  (:lifetimes r)
  (s (& r str)))

(define (main) : i64
  (let
    [a (arena.make)]
    [t (in-arena a (string.int->string 12345))]
    [v (View (& t))]
    (arena.destroy-safe! a)
    (string.string-length v.s)))