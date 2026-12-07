;; An indirect call that may assign a matched global is rejected while its payload is borrowed.
(defenum V
  (Bx (Box i64))
  (Num i64))

(define g : V
  (Num 0))

(define (run-with [f : (-> unit)]) : i64
  (match (& g)
    [(Bx b)
      (begin
        (f)
        (deref b))]
    [(Num n) n]))

(define (main) : i64
  (begin
    (set! g (Bx (box 9)))
    (run-with
      (lambda () : unit
        (set! g (Num 4103))))))