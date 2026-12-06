(import stdlib.string as s)
(import stdlib.vector)
(import (vector.vector i64 core) as ints)

(define (word) : String
  "#x")

(define (main) : i64
  (let
    [c : char (s.char-at (& (word)) 0)]
    (unless (= c '#') (return 1))
    (unless (= (s.string-ref (& (word)) 1) 'x') (return 2))
    (unless (= (s.string-length (& (word))) 2) (return 3))
    (unless (s.eq (& (word)) "#x") (return 4))
    (unless (s.string=? (& (word)) (& (word))) (return 5))
    (unless (= (s.string-length (& (s.copy (& (word))))) 2) (return 6))
    (unless (s.contains (& (s.concat (& (word)) "!")) "x!") (return 7))
    (unless (= (ints.len (& (ints.new))) 0) (return 8))
    42))