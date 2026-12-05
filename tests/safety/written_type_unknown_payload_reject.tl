;; An unknown enum payload type is reported at the written type (#8739).
(defenum Shape
  (Empty)
  (Full i64 (Box Nope)))

(define (main) : i64
  0)