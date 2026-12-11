;; C281 precision: an internal function returns a callback early; the caller
;; casts it to an integer, which joins the declared result type.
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

(define (pick [n : i64]) : (-> i64 i64)
  (when (> n 0) (return leak))
  leak)

(define (main) : i64
  (let
    [_a : u64
      (unsafe
        (cast (pick 1) : u64))]
    (with-scratch (go (mkf)))
    0))