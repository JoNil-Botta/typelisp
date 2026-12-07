;; Adversarial CTFE differential (#7063, #7863): u32 bit-xor at the top of the range.
;; The macro body evaluates the expression at compile time; main recomputes it
;; from globals at run time. Both must equal the runtime-semantics value.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [a : u32 (ann 4294967295 : u32)]
    [b : u32 (ann 1 : u32)]
    (comptime.expr-int (cast (bit-xor a b) : i64))))

(define ga : u32
  (ann 4294967295 : u32))
(define gb : u32
  (ann 1 : u32))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (cast (bit-xor ga gb) : i64)]
    (if (and (= c r) (= c 4294967294))
      42
      1)))