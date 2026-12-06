;; #10788 control: a struct holding an arena `String` is not a plain Copy value,
;; so built inside `with-arena` it keeps the region and cannot pass by value.
(import stdlib.string)

(defstruct Named
  (name String)
  (a i64)
  (b i64))

(define (use [n : Named]) : i64
  n.a)

(define (main) : i64
  (with-arena scratch (use (Named (string.copy "abc") 1 2))))