;; C281 probe e03: a C extern receives a function that returns the leaker; must
;; stay E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (go [f : (CFunc non-null (-> i32 i32))]) : i32
  (f (cast 1 : i32)))

(define (mkf) : (CFunc non-null (-> i32 i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32)))))

(define (getter) : (-> i64 i64)
  leak)

(extern (probe-reg-getter [g : (-> (-> i64 i64))]) : unit (:symbol "probe_reg_getter"))

(define (stash) : unit
  (probe-reg-getter getter))

(define (main) : i64
  (stash)
  (with-scratch (go (mkf)))
  0)