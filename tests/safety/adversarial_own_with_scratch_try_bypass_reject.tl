;; try's error exit must not bypass with-scratch clone-out.
(import stdlib.string)

(defenum Res
  (OkR i64)
  (ErrR String))

(define (fail) : Res
  (ErrR (string.int->string 123456789)))

(define (go) : Res
  (with-scratch (OkR (try (fail)))))

(define (main) : i64
  (match (go)
    [(OkR n) n]
    [(ErrR s)
      (let
        [u : String (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")]
        (if (string.eq (& s) "123456789")
          42
          7))]))