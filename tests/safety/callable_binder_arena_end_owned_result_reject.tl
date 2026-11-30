;; #9098: an arena-held value lent through a lambda that owns its lifetime is
;; still invalidated when the arena ends.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [o (arena.make-atomic)]
    [t (in-arena o (string.append "owner" "-text"))]
    [pick
      (lambda ([q : (& str)]) : (& str)
        q)]
    [view (pick (& t))]
    (begin
      (arena.destroy-safe! o)
      (string.string-length view))))