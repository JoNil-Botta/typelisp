;; C281 review probe w07: a callback-free extern data C function pointer of a
;; leaker's signature; must stay E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (mkf) : (CFunc non-null (-> i32 i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32)))))

(extern cf (:symbol "probe_cf") : (CFunc non-null (-> i32 i32)))

(define keep : (-> i32 i32)
  leak2)

(define (leak2 [x : i32]) : i32
  (set! leaked (string.append "a" "b"))
  x)

(define (go2 [f : (CFunc non-null (-> i32 i32))] [e : (-> i64 i64)]) : i32
  (cf (cast 1 : i32)))

(define (main) : i64
  (with-scratch (go2 (mkf) leak))
  0)