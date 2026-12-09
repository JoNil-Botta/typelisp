;; #11143 negative control: genuinely mismatched `(Box i32)` inside `in-arena` is rejected for `(Box i64)`.
(import stdlib.arena)

(define (main) : i64
  (let
    [s (arena.make)]
    [t : (Box i64) (in-arena s (box (ann -1 : i32)))]
    (deref t)))