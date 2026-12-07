;; Adversarial CTFE differential (#7063, #7863): i32 min and -1 narrow to u16.
;; The macro body evaluates the expression at compile time; main recomputes it
;; from globals at run time. Both must equal the runtime-semantics value.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [a : i32 (ann -2147483648 : i32)]
    [b : i32 (ann -1 : i32)]
    (comptime.expr-int
      (+ (cast (cast a : u16) : i64) (cast (cast b : u16) : i64)))))

(define ga : i32
  (ann -2147483648 : i32))
(define gb : i32
  (ann -1 : i32))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (+ (cast (cast ga : u16) : i64) (cast (cast gb : u16) : i64))]
    (if (and (= c r) (= c 65535))
      42
      1)))