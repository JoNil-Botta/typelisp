;; with-scratch clones into the active region, which still must not escape with-arena.
(import stdlib.string)

(define (main) : i64
  (let
    [t : String (with-arena r (with-scratch (string.int->string 4444)))]
    (string.string-length (& t))))