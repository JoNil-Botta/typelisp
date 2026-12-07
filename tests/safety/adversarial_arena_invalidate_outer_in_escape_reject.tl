;; An :invalidate call on the outer in-arena target is rejected inside a nested with-escape.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (release [o : (arena.Arena r) (:invalidate r)]) : unit
  (arena.destroy-safe! o))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [t (arena.make)]
    [n : i64
      (in-arena
        s
        (with-escape
          t
          (begin
            (release s)
            7)))]
    [k : String (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")]
    (+ n (string.string-length (& k)))))