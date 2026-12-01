;; #9256 accepted twin: each value is last used before its own arena ends, and
;; destroying one arena does not end the values of the other.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [a (arena.make)]
    [b (arena.make)]
    [left (in-arena a (string.append "a" "b"))]
    [right (in-arena b (string.append "cde" "fg"))]
    [n : i64 (string.string-length (& left))]
    (begin
      (arena.destroy-safe! a)
      (let
        [m : i64 (string.string-length (& right))]
        (begin
          (arena.destroy-safe! b)
          (+ 35 (+ n m)))))))