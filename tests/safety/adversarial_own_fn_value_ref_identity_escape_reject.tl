;; A reference passed through a function value keeps its region.
(import stdlib.string)

(define (id [x : (& str)]) : (& str)
  x)

(define (main) : i64
  (let
    [f : (-> (& str) (& str)) id]
    [base : String "aa"]
    [keep : (& base str) (& base)]
    (with-arena
      r
      (let
        [t : String (string.int->string 77777)]
        (set! keep (f (& t)))))
    (string.string-length keep)))