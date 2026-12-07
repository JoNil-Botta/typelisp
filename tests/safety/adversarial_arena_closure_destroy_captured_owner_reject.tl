;; A closure may not destroy a captured arena owner, even when called inside that arena.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [f : (-> unit)
      (lambda () : unit
        (arena.destroy-safe! s))]
    [n : i64
      (in-arena
        s
        (begin
          (f)
          7))]
    [k : String (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")]
    (+ n (string.string-length (& k)))))