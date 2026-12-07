;; A closure that allocates into a captured arena is called after the arena is destroyed.
(import stdlib.arena)

(define (main) : i64
  (let
    [owner (arena.make)]
    [f : (-> i64)
      (lambda () : i64
        (let
          [b (in-arena owner (box (ann 42 : i64)))]
          (deref b)))]
    (arena.destroy-safe! owner)
    (f)))