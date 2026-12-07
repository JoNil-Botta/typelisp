;; A with cleanup owner may not be reassigned inside with-escape to a value of the rewound arena.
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

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    (with
      ([x (in-arena s (string.append "in" "it")) check])
      (with-escape
        s
        (begin
          (set! x (in-arena s (string.int->string 123456789)))
          0))
      (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))
      0)
    seen))