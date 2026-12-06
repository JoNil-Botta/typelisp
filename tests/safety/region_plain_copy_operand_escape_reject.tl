;; #10788 control: a plain Copy constructor with a tagged field operand keeps
;; that region and cannot leave `with-arena`.
(defstruct Triple
  (a i64)
  (b i64)
  (c i64))

(define (main) : i64
  (let
    [t : Triple
      (with-arena
        r
        (let
          [n : (in r i64) 3]
          (Triple n 2 3)))]
    t.c))