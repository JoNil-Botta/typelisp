;; #9256: an `:invalidate` call through a closure that captures a value of the
;; arena the call ends, under the local lifetime `y`. The closure reads the
;; capture after it destroys the arena.
(import stdlib.arena)

(define (main) : i64
  (let
    [ar (arena.make)]
    [cell (in-arena ar (box (ann 42 : i64)))]
    [y : i64 1]
    [w : (& y i64) (& (deref cell))]
    [k
      (lambda ([o : (arena.Arena r) (:invalidate r)]) : i64
        (begin
          (arena.destroy-safe! o)
          (deref w)))]
    (k ar)))