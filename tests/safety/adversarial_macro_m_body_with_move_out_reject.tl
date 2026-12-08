;; #7863 metamorphic macro corpus: the whole body is emitted by a zero-operand `defmacro`;
;; the program must be rejected (E0211) exactly like the hand-written form.
(defmacro (c200-gen) : Expr
  `(begin
    (with ([h (Handle 5) close-handle]) (consume h))))

(define closed : i64
  0)

(define (close-fd [fd : i64]) : unit
  (set! closed (+ closed fd)))

(defstruct Handle
  (:cleanup close-handle)
  (fd i64 (:cleanup close-fd)))

(define (consume [h : Handle]) : i64
  (let
    [v h.fd]
    (close-handle h)
    v))

(define (main) : i64
  (c200-gen))