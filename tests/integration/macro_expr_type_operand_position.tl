;; A macro that only reads `expr-type` of its operand and returns it unchanged
;; is transparent to the operand's position (#10965): a `&mut` of a by-value
;; place as an immediate call argument, and a lambda capturing a reference as a
;; `let` initializer.
(import stdlib.comptime)

(defmacro (typed-id [e : Expr]) : Expr
  (let
    [_t (comptime.expr-type e)]
    e))

(defstruct Counter
  (n i64))

(define (bump [c : (&mut Counter)]) : unit
  (set! c.n (+ c.n 1)))

(define (closure-read) : i64
  (let
    [s (Counter 8)]
    [r (& s)]
    [f
      (typed-id
        (lambda () : i64
          r.n))]
    (f)))

(define (main) : i64
  (let
    [c (Counter 33)]
    (bump (typed-id (&mut c)))
    (+ c.n (closure-read))))