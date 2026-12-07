;; A region box must not be stored into an outer box of boxes.
(define (main) : i64
  (let
    [outer : (Box (Box i64)) (box (box 1))]
    (with-arena r (set! (deref outer) (box 9)))
    (deref (deref outer))))