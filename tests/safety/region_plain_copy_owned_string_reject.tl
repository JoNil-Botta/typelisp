;; #10788 control: an arena-owned `String` passed to an owned parameter keeps
;; its region; since #10616 the pass itself is admitted, so the callee stores
;; it into a global, which is rejected.
(import stdlib.string)

(define kept : String
  "")

(define (take [s : String]) : i64
  (set! kept s)
  (string.string-length (& kept)))

(define (main) : i64
  (with-arena scratch (take (string.copy "abc"))))