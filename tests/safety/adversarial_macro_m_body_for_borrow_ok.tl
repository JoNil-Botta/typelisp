;; #7863 metamorphic macro corpus: the whole body is emitted by a zero-operand `defmacro`;
;; the program must be accepted.
(defmacro (c200-gen) : Expr
  `(begin
    (let
      [items : (Array i64 4) (array 1 2 3 4)]
      [acc : i64 0]
      (for [x (& items)]
        (set! acc (+ acc (deref x))))
      acc)))

(define (main) : i64
  (c200-gen))