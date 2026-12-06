;; #10788 control: a Copy struct holding a function value is not plain data; a
;; call result of it inside `with-arena` keeps the region.
(defstruct Handler
  (f (-> i64))
  (a i64)
  (b i64))

(define (make [x : i64]) : Handler
  (Handler
    (lambda ()
      x)
    1
    2))

(define (use [h : Handler]) : i64
  h.a)

(define (main) : i64
  (with-arena scratch (use (make 3))))