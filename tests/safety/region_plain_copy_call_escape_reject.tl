;; #10788 control: a plain Copy call result takes no allocation tag, but it
;; keeps the region of a tagged argument and cannot leave `with-arena`.
(defstruct Triple
  (a i64)
  (b i64)
  (c i64))

(define (make [p : (& p i64)] [n : (in p i64)]) : Triple
  (Triple
    (if (= n 3)
      1
      0)
    2
    3))

(define (main) : i64
  (let
    [t : Triple
      (with-arena
        r
        (let
          [n : (in r i64) 3]
          (make (& n) n)))]
    t.c))