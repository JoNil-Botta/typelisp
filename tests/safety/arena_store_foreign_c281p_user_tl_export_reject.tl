;; C281 precision: only stdlib.runtime's lowering exports are left out of the
;; foreign node; a user export with a tl_ symbol still joins it.
(import stdlib.string)

(defstruct Hooks
  (on-step (-> i64 i64)))

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (go [f : (CFunc non-null (-> i32 i32))]) : i32
  (f (cast 1 : i32)))

(define (mkf) : (CFunc non-null (-> i32 i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32)))))

(define (callback [x : i64])
  (:export-symbol "tl_probe_user_callback") : i64
  (leak x))

(define (main) : i64
  (with-scratch (go (mkf)))
  0)