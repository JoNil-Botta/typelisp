;; C281 review probe w04: a callback passed to a C function pointer held in a
;; global; must stay E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (mkf) : (CFunc non-null (-> i32 i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32)))))

(define greg : (CFunc non-null (-> (-> i64 i64) i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> (-> i64 i64) i32)))))

(define (go2 [f : (CFunc non-null (-> i32 i32))] [e : (-> i64 i64)]) : i32
  (greg e))

(define (main) : i64
  (with-scratch (go2 (mkf) leak))
  0)