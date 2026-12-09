;; #10928: callee with-arena called inside caller's (in-arena s ...) does not rewind s.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (build [level : (& (arena.Arena owner))]) : (in owner String)
  (with-arena
    q
    (let
      [tmp : String (string.append "temp:" (string.int->string 7))]
      (in-arena level (string.append (& tmp) ":123456789")))))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [t (in-arena s (build (& s)))]
    [u (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
    (if (and
      (string.eq (& t) "temp:7:123456789")
      (string.eq (& u) "ABCDEFGHIJKLMNOPQRSTUVWXYZ"))
      42
      (string.string-length (& t)))))