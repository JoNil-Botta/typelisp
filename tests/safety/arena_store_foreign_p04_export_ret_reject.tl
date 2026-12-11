;; C281 review probe p04: a C export returns the function; must stay E0205.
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

(define (get-cb)
  (:export-symbol "tl_probe_get_cb") : (-> i64 i64)
  leak)

(define (main) : i64
  (with-scratch (go (mkf)))
  0)