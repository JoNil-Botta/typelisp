;; return must not bypass with-scratch clone-out.
(import stdlib.string)

(define (mk) : String
  (with-scratch (return (string.int->string 123456789))))

(define (main) : i64
  (let
    [t : String (mk)]
    [u : String (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")]
    (if (string.eq (& t) "123456789")
      42
      7)))