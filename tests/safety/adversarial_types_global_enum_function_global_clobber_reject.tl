;; A call through a function global that may assign a matched global is rejected.
(defenum V
  (Bx (Box i64))
  (Num i64))

(define g : V
  (Num 0))

(define (clobber) : unit
  (set! g (Num 4103)))

(define hook : (-> unit)
  clobber)

(define (main) : i64
  (begin
    (set! g (Bx (box 9)))
    (match (& g)
      [(Bx b)
        (begin
          (hook)
          (deref b))]
      [(Num n) n])))