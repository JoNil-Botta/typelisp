;; C281 precision: in a build, the stdlib.runtime lowering exports (str-view,
;; substring, string-concat*) are the lowering's ABI, not foreign entry points;
;; a scoped-arena CFunc call with storage arguments builds and runs.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (mkf) : (CFunc non-null (-> i32 i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32)))))

(define (go2 [f : (CFunc non-null (-> i32 i32))] [e : (-> i64 i64)]) : i32
  (f (cast 1 : i32)))

(define armed : i64
  0)

(define (main) : i64
  (if (!= armed 0)
    (cast (with-scratch (go2 (mkf) leak)) : i64)
    42))