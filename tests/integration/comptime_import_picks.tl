(defstruct Picked
  (value i64))

(define (pick [comptime T : type] [value : T]) : T
  value)

(define (addn [comptime n : i64] [value : i64]) : i64
  (+ value n))

(define (plain [value : i64]) : i64
  value)