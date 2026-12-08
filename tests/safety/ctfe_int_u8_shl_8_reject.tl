;; #10921: u8 shl by its width traps at runtime.
;; Runtime traps here, so CTFE must reject it with a located diagnostic.
(import stdlib.comptime)

(defmacro (m) : Expr
  (let
    [one : u8 (ann 1 : u8)]
    (comptime.expr-int (cast (shl one 8) : i64))))

(define (main) : i64
  (m))