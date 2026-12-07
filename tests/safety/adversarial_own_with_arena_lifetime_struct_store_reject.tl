;; A lifetime-parameterized struct must not take a reference to a region-local.
(import stdlib.string)

(defstruct View
  (:lifetimes r)
  (s (& r str)))

(define (main) : i64
  (let
    [base : String "aa"]
    [v : (View base) (View (& base))]
    (with-arena
      r
      (let
        [t : String (string.int->string 77777)]
        (set! v (View (& t)))))
    (string.string-length v.s)))