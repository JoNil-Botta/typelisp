;; A with scope whose cleanup destroys the active in-arena target is rejected.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [n : i64 (in-arena s (with ([a s arena.destroy-safe!]) 7))]
    [k : String (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")]
    (+ n (string.string-length (& k)))))