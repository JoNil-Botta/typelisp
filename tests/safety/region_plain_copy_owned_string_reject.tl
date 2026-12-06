;; #10788 control: an arena-owned `String` cannot pass to an owned parameter.
(import stdlib.string)

(define (take [s : String]) : i64
  (string.string-length (& s)))

(define (main) : i64
  (with-arena scratch (take (string.copy "abc"))))