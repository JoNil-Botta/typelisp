;; C285: the call that assigns the borrowed global goes through a function
;; value passed down to a helper (the indirect union).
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

(define (clear!) : unit
  (set! cell Cell.Empty))

(define (run-twice [f : (-> unit)]) : unit
  (f)
  (f))

(define (main) : i64
  (warm)
  (match (& cell)
    [(Cell.Text s)
      (begin
        (run-twice clear!)
        (string.string-length s))]
    [(Cell.Empty) 0]))