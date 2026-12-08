;; A call that may assign a matched global is rejected while its payload is borrowed.
(import stdlib.string)

(defenum V
  (Str String)
  (Num i64))

(define g : V
  (Str "abc"))

(define (clobber) : unit
  (set! g (Num 4103)))

(define (main) : i64
  (match (& g)
    [(Str s)
      (begin
        (clobber)
        (string.string-length s))]
    [(Num n) n]))