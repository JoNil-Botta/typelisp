;; A return from in-arena restores the active arena before an enclosing with cleanup allocates.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define seen : i64
  0)

(define (check [v : String]) : unit
  (set!
    seen
    (if (string.eq (& v) "123456789")
      42
      (string.string-length (& v)))))

(define g : String
  "init")

(define (leak [_x : i64]) : unit
  (set! g (string.int->string 123456789)))

(define (work [owner : (& (arena.Arena o))]) : i64
  (with ([x 1 leak]) (in-arena owner (return 5))))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [n (work (& s))]
    (arena.destroy-safe! s)
    (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")
    (if (string.eq (& g) "123456789")
      42
      (string.string-length (& g)))))