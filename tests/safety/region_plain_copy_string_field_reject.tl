;; #10788 control: a struct holding an arena `String` is not a plain Copy value,
;; so built inside `with-arena` it keeps the region; since #10616 the pass
;; itself is admitted, so the callee stores it into a global, which is rejected.
(import stdlib.string)

(defstruct Named
  (name String)
  (a i64)
  (b i64))

(define kept : Named
  (Named "" 0 0))

(define (use [n : Named]) : i64
  (set! kept n)
  kept.a)

(define (main) : i64
  (with-arena scratch (use (Named (string.copy "abc") 1 2))))