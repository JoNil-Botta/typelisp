;; #8806: storing a shorter-region value into a region-tagged binding reports
;; E0205 at the set! with secondary labels, not E0206 expected String, found String.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make)]
    [kept : String (in-arena owner (string.append "a" "b"))]
    (with-arena r (set! kept (string.int->string 1234567)))
    (string.string-length (& kept))))