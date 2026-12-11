;; C281 probe x05b: a lambda bound to a local cast to an integer (x05 with
;; lambda syntax); must stay E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (mkf) : (CFunc non-null (-> i32 i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32)))))

(define (go2 [f : (CFunc non-null (-> i32 i32))] [e : (-> i64 i64)]) : i32
  (let
    [c : (-> i64 i64)
      (lambda [[x : i64]] : i64
        (e x))]
    (unsafe
      (cast c : u64)))
  (f (cast 1 : i32)))

(define (main) : i64
  (with-scratch (go2 (mkf) leak))
  0)