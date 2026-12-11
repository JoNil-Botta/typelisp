(import fam)
(import mutual_b)
(import stdlib.str_cat)
(import stdlib.string)

(fam.gen a-str)

(define (use-b [c : char]) : i64
  (string.string-length (str_cat.str-cat "'" (mutual_b.b-str c) "'")))