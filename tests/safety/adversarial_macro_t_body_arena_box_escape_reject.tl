;; #7863 metamorphic macro corpus: the body is a `[comptime T : type]` template instance;
;; the program must be rejected (E0205) exactly like the hand-written form.
(define (c200-body [comptime T : type]) : i64
  (let
    [b (with-arena r (box (ann 5 : i64)))]
    (deref b)))

(define (main) : i64
  (c200-body (type i64)))