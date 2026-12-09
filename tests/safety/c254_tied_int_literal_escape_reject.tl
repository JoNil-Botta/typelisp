;; #8806 D03/D04: the region-tagged result of (tied p 1) still cannot escape
;; through a plain return type (E0205).
(define (tied [p : (& p i64)] [v : (in p i64)]) : (in p i64)
  v)

(define (escape [p : (& p i64)]) : i64
  (tied
    p
    (let
      [a 1]
      2)))

(define (main) : i64
  (let
    [x : i64 0]
    (escape (& x))))