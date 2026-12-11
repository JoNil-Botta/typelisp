;; C281 review probe v10: the callee passes its function parameter to a local C
;; function pointer; must stay E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (mkf) : (CFunc non-null (-> i32 i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32)))))

(defstruct Hooks
  (on-step (-> i64 i64)))

(define (go2 [f : (CFunc non-null (-> i32 i32))] [e : (-> i64 i64)]) : i32
  (let
    [r : (CFunc non-null (-> (-> i64 i64) i32))
      (c-fn-check (ptr-null : (CFunc nullable (-> (-> i64 i64) i32))))]
    (r e))
  (f (cast 1 : i32)))

(define (main) : i64
  (with-scratch (go2 (mkf) leak))
  0)