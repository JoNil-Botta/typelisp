;; C281 review probe v11: the callee writes its function parameter into a slot a
;; C function pointer returns; must stay E0205.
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
    [s : (CFunc non-null (-> (MutPtr (-> i64 i64))))
      (c-fn-check (ptr-null : (CFunc nullable (-> (MutPtr (-> i64 i64))))))]
    (unsafe
      (ptr-write! (s) e)))
  (f (cast 1 : i32)))

(define (main) : i64
  (with-scratch (go2 (mkf) leak))
  0)