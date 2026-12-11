;; C281 review probe w03: an extern data C function pointer called through a
;; local alias; must stay E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (mkf) : (CFunc non-null (-> i32 i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32)))))

(extern reg (:symbol "probe_reg") : (CFunc non-null (-> (-> i64 i64) i32)))

(define (go2 [f : (CFunc non-null (-> i32 i32))] [e : (-> i64 i64)]) : i32
  (let
    [r : (CFunc non-null (-> (-> i64 i64) i32)) reg]
    (r e)))

(define (main) : i64
  (with-scratch (go2 (mkf) leak))
  0)