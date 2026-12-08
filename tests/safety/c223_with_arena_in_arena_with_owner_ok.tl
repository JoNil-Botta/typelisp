;; #10928: with cleanup owner initialized inside (in-arena s (with-arena r (in-arena s ...))) survives with-arena exit.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define seen : i64
  0)

(define (check-owner [v : String]) : unit
  (set!
    seen
    (if (string.eq (& v) "123456789")
      42
      (string.string-length (& v)))))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    (with
      ([x
          (in-arena
            s
            (with-arena r (in-arena s (string.int->string 123456789))))
          check-owner])
      (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))
      0)
    seen))