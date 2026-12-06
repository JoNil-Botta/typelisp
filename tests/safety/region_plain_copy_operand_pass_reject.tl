;; #10788 control: a plain Copy constructor takes no allocation tag, but it
;; keeps the region of a tagged field operand, which cannot pass by value.
(defstruct Triple
  (a i64)
  (b i64)
  (c i64))

(define (use [t : Triple]) : i64
  t.c)

(define (main) : i64
  (with-arena
    r
    (let
      [n : (in r i64) 3]
      (use (Triple n 2 3)))))