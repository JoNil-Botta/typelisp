;; Adversarial CTFE differential (#7063, #7863): u64 max narrows to u32 max.
;; The macro body evaluates the expression at compile time; main recomputes it
;; from globals at run time. Both must equal the runtime-semantics value.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [a : u64 (ann 18446744073709551615 : u64)]
    [b : u64 (ann 0 : u64)]
    (comptime.expr-int (cast (cast (bit-or a b) : u32) : i64))))

(define ga : u64
  (ann 18446744073709551615 : u64))
(define gb : u64
  (ann 0 : u64))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (cast (cast (bit-or ga gb) : u32) : i64)]
    (if (and (= c r) (= c 4294967295))
      42
      1)))