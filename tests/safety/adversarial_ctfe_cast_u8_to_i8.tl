;; Adversarial CTFE differential (#7063, #7863): u8 255 reinterprets as i8 -1.
;; The macro body evaluates the expression at compile time; main recomputes it
;; from globals at run time. Both must equal the runtime-semantics value.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [a : u8 (ann 255 : u8)]
    [b : u8 (ann 0 : u8)]
    (comptime.expr-int (cast (cast (bit-or a b) : i8) : i64))))

(define ga : u8
  (ann 255 : u8))
(define gb : u8
  (ann 0 : u8))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (cast (cast (bit-or ga gb) : i8) : i64)]
    (if (and (= c r) (= c -1))
      42
      1)))