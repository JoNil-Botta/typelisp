;; Adversarial check: calling a function that mutates a global while that global is borrowed.
(import stdlib.string)

(defenum Cell
  (Text String)
  (Empty))

(define cell : Cell
  (Cell.Text "hello"))

(define (clear-cell!) : unit
  (set! cell Cell.Empty))

(define (main) : i64
  (match (& cell)
    [(Cell.Text s)
      (begin
        (clear-cell!)
        (string.string-length s))]
    [(Cell.Empty) 0]))