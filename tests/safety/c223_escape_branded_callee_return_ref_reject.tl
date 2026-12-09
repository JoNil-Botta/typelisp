;; #10929: branded callee returning (& owner i64) inside (with-escape s ...) has owner remapped to scratch-region and cannot escape.
(import stdlib.arena)

(define (alloc-ref [a : (& (arena.Arena owner))]) : (& owner i64)
  (in-arena
    a
    (let
      [cell (box (ann 9 : i64))]
      (& (deref cell)))))

(define (main) : i64
  (let
    [s (arena.make)]
    [init (in-arena s (box (ann 1 : i64)))]
    [r : (& s i64) (& (deref init))]
    (with-escape s (set! r (alloc-ref (& s))) 0)
    (deref r)))