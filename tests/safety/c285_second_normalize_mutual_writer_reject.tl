;; C285: the assignment is reached only through mutual recursion; the borrow of
;; the global is still live across the call, so it is rejected.
(import stdlib.string)

(defenum Cell
  (Text String)
  (Empty))

(define cell : Cell
  (Cell.Text "hello"))

;; Borrows a temporary that has a cleanup: once the effect graph collects it,
;; bodies typed later may still add cleanup edges (the graph grows), which is
;; when a body is normalized once with its predicted global writes.
(define (temp-len) : i64
  (string.string-length (& (string.int->string 12345))))

(define (warm) : i64
  (match (& cell)
    [(Cell.Text s) (+ (string.string-length s) (temp-len))]
    [(Cell.Empty) (temp-len)]))

(define (ping! [n : i64]) : unit
  (when (> n 0) (pong! (- n 1))))

(define (pong! [n : i64]) : unit
  (if (= n 1)
    (set! cell Cell.Empty)
    (ping! n)))

(define (main) : i64
  (warm)
  (match (& cell)
    [(Cell.Text s)
      (begin
        (ping! 4)
        (string.string-length s))]
    [(Cell.Empty) 0]))