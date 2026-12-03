(import outer)
(import stdlib.io)

(defstruct Element
  (value i64))

(define (main) : i64
  (let
    [data : (Array Element 2) (array (Element 7) (Element 11))]
    [index : i64
      (outer.offset
        (if (= (io.arg-count) 1)
          43
          1))]
    (outer.read-place (__tl-project-field (array-ref data index) value))))