;; Region values must not leave with-arena through try's error exit.
(import stdlib.string)

(defenum Res
  (OkR i64)
  (ErrR String))

(define (fail) : Res
  (ErrR (string.int->string 98765)))

(define (go) : Res
  (with-arena r (OkR (try (fail)))))

(define (main) : i64
  (match (go)
    [(OkR n) n]
    [(ErrR s) (string.string-length (& s))]))