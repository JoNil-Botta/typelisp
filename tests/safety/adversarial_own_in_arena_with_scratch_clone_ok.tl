;; with-scratch inside in-arena clones into the target before reclaiming.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s : arena.Arena (arena.make)]
    [t : String (in-arena s (with-scratch (string.int->string 123456789)))]
    [u : String (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
    (if (string.eq (& t) "123456789")
      42
      7)))