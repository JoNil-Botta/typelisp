;; #7063 adversarial stdlib: a hand-built utf8 Iter with back past the text reports Invalid.
(import stdlib.string_utf8 as utf8)

(define (main) : i64
  (let
    [s : String "abc"]
    [it : (utf8.Iter s) (utf8.Iter (& s) 2 1000 false)]
    (match (utf8.next (&mut it))
      [(utf8.IterNext.Invalid _) 42]
      [_ 2])))