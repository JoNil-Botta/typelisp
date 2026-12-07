;; A struct cannot be cast to another struct of the same layout.
(defstruct S
  (a i64))

(defstruct T
  (b i64))

(define (main) : i64
  (let
    [t : T (cast (S 1) : T)]
    t.b))