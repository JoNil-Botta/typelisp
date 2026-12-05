;; An unknown let-annotation type is reported at the written type (#8739).
(define (main) : i64
  (let
    [v : Nope 0]
    0))