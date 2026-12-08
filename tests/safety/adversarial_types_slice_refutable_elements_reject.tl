;; Slice arms with refutable elements do not cover a length.
(define (f [xs : (& (Slice i64))]) : i64
  (match xs
    [(slice) 0]
    [(slice 1 & _) 1]))

(define (main) : i64
  (let
    [a : (Array i64 2) (array 2 3)]
    (f (& a))))