(import stdlib.string)

(defenum Slot
  (Empty)
  (Full String)
  (Num i64))

(define cell : Slot
  (Empty))

(define (setup) : unit
  (set! cell (Full (string.append "hello" "-there"))))

(define (reset) : unit
  (set! cell (Num 1234567)))