;; A Copy array stays reusable after a loop over it breaks early: 1 + 6 = 7.
(define (main) : i64
  (let
    [items : (Array i64 3) (array 1 2 3)]
    [sum : i64 0]
    (for [x items]
      (+= sum x)
      (break))
    (for [x items]
      (+= sum x))
    sum))