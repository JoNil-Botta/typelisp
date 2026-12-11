;; C281 probe e05: the address of a global struct holding the function; must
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

(defstruct Hooks
  (on-step (-> i64 i64)))

(define ghooks : Hooks
  (Hooks leak))

(define (stash) : u64
  (unsafe
    (ptr->int (ptr-addr-of ghooks))))

(define (main) : i64
  (stash)
  (with-scratch (go (mkf)))
  0)