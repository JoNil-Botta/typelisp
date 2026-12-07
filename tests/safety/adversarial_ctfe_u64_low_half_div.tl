;; Adversarial CTFE differential (#7063, #7863): u64 division below 2^63.
;; The macro body evaluates the expression at compile time; main recomputes it
;; from globals at run time. Both must equal the runtime-semantics value.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [a : u64 (ann 9223372036854775807 : u64)]
    [b : u64 (ann 2 : u64)]
    (comptime.expr-int (cast (/ a b) : i64))))

(define ga : u64
  (ann 9223372036854775807 : u64))
(define gb : u64
  (ann 2 : u64))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (cast (/ ga gb) : i64)]
    (if (and (= c r) (= c 4611686018427387903))
      42
      1)))