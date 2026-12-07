;; #7863 metamorphic macro corpus: a helper is a `[comptime T : type]` template instantiated at i64;
;; the program must be rejected (E0205) exactly like the hand-written form.
(define (make [comptime T : type] [n : (& i64)]) : (-> i64)
  (lambda () : i64
    (+ (deref n) 1)))

(define (main) : i64
  (let
    [x : i64 4]
    ((make (type i64) (& x)))))