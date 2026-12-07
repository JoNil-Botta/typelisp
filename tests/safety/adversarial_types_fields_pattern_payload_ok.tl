;; A by-name `fields` pattern inside a payload binds the named fields, renamed or not.
(defstruct P
  (x i64)
  (y i64)
  (z i64))

(defenum E
  (Has P)
  (No))

(define (f [e : E]) : i64
  (match e
    [(Has (fields z [q x])) (+ z q)]
    [No 0]))

(define (main) : i64
  (f (Has (P 4 100 5))))