;; rewind-safe! of the outer in-arena target is rejected inside a nested with-escape of another arena.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [t (arena.make)]
    [p (arena.phase s)]
    [n : i64
      (in-arena
        s
        (with-escape
          t
          (begin
            (arena.rewind-safe! p)
            7)))]
    [k : String (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")]
    (+ n (string.string-length (& k)))))