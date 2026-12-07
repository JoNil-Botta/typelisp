;; #7863 metamorphic macro corpus: the whole body is emitted by an i64-typed `defmacro`;
;; the program must be rejected (E0207) exactly like the hand-written form.
(defmacro (c200-gen) : i64
  `(begin
    (let
      [c (Counter 4)]
      [r (& c)]
      (set! c.n 9)
      r.n)))

(defstruct Counter
  (n i64))

(define (main) : i64
  (c200-gen))