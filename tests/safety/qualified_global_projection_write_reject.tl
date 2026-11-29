(module qualified_global_projection.owner)

(defstruct State
  (value i64))

(define state : State
  (State 42))

(define (peek [value : (& i64)] [extra : i64]) : i64
  (+ (deref value) extra))

(define (main) : i64
  (peek
    (& qualified_global_projection.owner.state.value)
    (begin
      (set! state.value 0)
      0)))