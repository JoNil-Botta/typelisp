;: A body that only reads reference parameters but returns the one whose
;: lifetime the signature does not promise.
(define (pick [x : (& a i64)] [y : (& b i64)]) : (& a i64)
  y)

(define (main) : i64
  (let
    [one : i64 1]
    [two : i64 2]
    (deref (pick (& one) (& two)))))