;; C285: a body borrowing a move-only global is normalized once with the global
;; writes of its calls. A callee that assigns the global only at the bottom of
;; its own recursion still conflicts with the live borrow.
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

(define (drain! [depth : i64]) : unit
  (if (= depth 0)
    (set! cell Cell.Empty)
    (drain! (- depth 1))))

(define (main) : i64
  (warm)
  (match (& cell)
    [(Cell.Text s)
      (begin
        (drain! 3)
        (string.string-length s))]
    [(Cell.Empty) 0]))