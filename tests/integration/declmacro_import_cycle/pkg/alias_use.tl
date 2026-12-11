(import pkg.alias_gen)
(import stdlib.str_cat)
(import stdlib.string)

(define (use-gen [c : char]) : i64
  (string.string-length (str_cat.str-cat "'" (alias_gen.gen-str c) "'")))