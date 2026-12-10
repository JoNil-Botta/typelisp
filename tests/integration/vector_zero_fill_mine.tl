;; A user module with its own `with-capacity`/`push-ref!` spelling, for
;; vector_zero_fill_loop.tl: its zero-push loop must stay a loop.
(define pushes : i64
  0)

(defstruct Vec
  (len i64))

(define (with-capacity [_capacity : i64]) : Vec
  (Vec 0))

(define (push-ref! [v : (&mut v Vec)] [value : i64]) : unit
  (set! pushes (+ pushes 1))
  (set! v.len (+ v.len value 1)))