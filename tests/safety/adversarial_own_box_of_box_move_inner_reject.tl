;; Moving the inner box out of a box of boxes moves the outer box.
(import stdlib.string)

(define (eat [s : (Box String)]) : i64
  (string.string-length (& (deref s))))

(define (main) : i64
  (let
    [b : (Box (Box String)) (box (box (string.int->string 123)))]
    (eat (deref b))
    (string.string-length (& (deref (deref b))))))