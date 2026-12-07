;; A slice pattern of the wrong length over a borrowed fixed array is rejected.
(define (f [xs : (& (Array i64 2))]) : i64
  (match xs
    [(slice a b c) (+ a b)]
    [_ 0]))

(define (main) : i64
  (let
    [a : (Array i64 2) (array 2 3)]
    (f (& a))))