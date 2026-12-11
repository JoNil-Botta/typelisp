;; #8750: a local binding shadowing a global keeps its lexical lifetime and cannot escape.
(define g : i64
  42)

(define (main) : i64
  (let
    [r
      (let
        [g : i64 99]
        (& g))]
    (deref r)))