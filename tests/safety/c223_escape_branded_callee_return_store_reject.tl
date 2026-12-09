;; #10929: branded callee returning (in owner String) inside (with-escape s ...) cannot be stored into outer binding t.
(import stdlib.arena)
(import stdlib.string)

(define (alloc-in [a : (& (arena.Arena owner))]) : (in owner String)
  (in-arena a (string.int->string 123456789)))

(define (main) : i64
  (let
    [s (arena.make)]
    [t (in-arena s (string.append "in" "it"))]
    (with-escape s (set! t (alloc-in (& s))) 0)
    (string.string-length (& t))))