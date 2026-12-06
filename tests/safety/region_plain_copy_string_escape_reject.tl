;; #10788 control: an arena-tagged non-Copy value cannot leave `with-arena`.
(import stdlib.string)

(define (escape) : String
  (with-arena scratch (string.copy "abc")))

(define (main) : i64
  0)