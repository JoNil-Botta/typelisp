;; #8890: a local binder named `program` must not store into `(&mut s (& program i64))`.
(define (leak [slot : (&mut s (& program i64))]) : unit
  (let
    [program : i64 42]
    (set! (deref slot) (& program))))

(define (main) : i64
  0)