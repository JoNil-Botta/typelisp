(defstruct Owner
  (:cleanup close-owner)
  (n i64))

(define (main) : i64
  (let
    [left (Owner 1)]
    [right (Owner 1)]
    (if (!=
      left
      (begin
        (close-owner left)
        right))
      1
      0)))