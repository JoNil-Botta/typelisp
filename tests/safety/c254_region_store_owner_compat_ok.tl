;; #8806: storing a region-compatible owner-region value into an owner-region
;; binding still checks.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make)]
    [kept : String (in-arena owner (string.append "a" "b"))]
    (set! kept (in-arena owner (string.int->string 1234567)))
    (string.string-length (& kept))))