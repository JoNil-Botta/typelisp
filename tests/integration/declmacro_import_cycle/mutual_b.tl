(import fam)
(import mutual_a)
(import stdlib.str_cat)
(import stdlib.string)

(fam.gen b-str)

(define (use-a [c : char]) : i64
  (+ (string.string-length (str_cat.str-cat "'" (mutual_a.a-str c) "'")) 35))