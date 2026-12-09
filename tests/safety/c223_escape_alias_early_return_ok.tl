;; #10923: early return out of an aliased with-escape destroys the temp arena without rewinding the caller's arena.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (helper [a : arena.Arena] [stop : bool]) : i64
  (in-arena
    a
    (with-escape
      a
      (let
        [tmp : String (string.int->string 999)]
        (if stop
          (return (string.string-length (& tmp)))
          0)))))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s : arena.Arena (arena.make)]
    [kept : String (in-arena s (string.int->string 123456789))]
    [n : i64 (helper s true)]
    [u : String (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
    (if (and
      (= n 3)
      (string.eq (& kept) "123456789")
      (string.eq (& u) "ABCDEFGHIJKLMNOPQRSTUVWXYZ"))
      42
      1)))