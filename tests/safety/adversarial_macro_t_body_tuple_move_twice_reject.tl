;; #7863 metamorphic macro corpus: the body is a `[comptime T : type]` template instance;
;; the program must be rejected (E0208) exactly like the hand-written form.
(import stdlib.string)

(define (take [s : String]) : i64
  (string.string-length (& s)))

(define (c200-body [comptime T : type]) : i64
  (let
    [t (tuple (string.copy "ab") (string.copy "cde"))]
    [x (take (tuple-ref t 0))]
    (+ x (take (tuple-ref t 0)))))

(define (main) : i64
  (c200-body (type i64)))