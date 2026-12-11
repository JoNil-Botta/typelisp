;; C281 precision: a struct-pattern local holds part of its scrutinee; cast
;; to an integer it still joins the scrutinee's function types.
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

(define (make) : Hooks
  (Hooks leak))

(define (main) : i64
  (match (make)
    [(Hooks f)
      (let
        [_a : u64
          (unsafe
            (cast f : u64))]
        unit)])
  (with-scratch (go (mkf)))
  0)