;; #7863 metamorphic macro corpus: the whole body is emitted by a zero-operand `defmacro`;
;; the program must be rejected (E0205) exactly like the hand-written form.
(defmacro (c200-gen) : Expr
  `(begin
    (let
      [r (with ([h (Handle 5) close-handle]) (& h))]
      r.fd)))

(defstruct Handle
  (:cleanup close-handle)
  (fd i64))

(define (main) : i64
  (c200-gen))