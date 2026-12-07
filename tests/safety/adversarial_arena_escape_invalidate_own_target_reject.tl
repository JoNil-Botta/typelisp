;; A with-escape body may not pass its own scratch arena to an :invalidate call.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (release [o : (arena.Arena r) (:invalidate r)]) : unit
  (arena.destroy-safe! o))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [n : i64
      (with-escape
        s
        (begin
          (release s)
          7))]
    (+ n (string.string-length (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")))))