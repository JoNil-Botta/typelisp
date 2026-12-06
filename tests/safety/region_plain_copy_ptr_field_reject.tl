;; #10788 control: a Copy struct holding a raw pointer is not plain data; a
;; call result of it inside `with-arena` keeps the region.
(defstruct Cursor
  (at (Ptr i64))
  (a i64)
  (b i64))

(define (make) : Cursor
  (Cursor (ptr-null : (Ptr i64)) 1 2))

(define (use [c : Cursor]) : i64
  c.a)

(define (main) : i64
  (with-arena scratch (use (make))))