;; #10923: lazy default arena initialization inside with-escape's scratch expression must still detect aliasing.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [t
      (with-escape
        (begin
          (let
            [_init (string.int->string 1)]
            (arena.current)))
        (string.int->string 123456789))]
    [_overwrite (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")]
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))