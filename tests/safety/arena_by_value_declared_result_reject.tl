;; #10616 control: a callee whose declared result names the caller's arena
;; brand receives an active-arena value by value; its result also carries the
;; active arena, so it cannot leave the with-arena.
(import stdlib.arena)
(import stdlib.string)

(define (pick [a : (arena.Arena q)] [text : String]) : (in q String)
  (in-arena a (string.append text "")))

(define (leak [a : (arena.Arena q)]) : (in q String)
  (with-arena r (pick a (string.int->string 1234567))))

(define (main) : i64
  (let
    [owner (arena.make)]
    [n : i64 (string.string-length (& (leak owner)))]
    (arena.destroy-safe! owner)
    n))