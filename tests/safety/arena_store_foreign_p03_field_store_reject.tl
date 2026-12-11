;; C281 review probe p03: a function stored in a struct field behind a raw
;; pointer; must stay E0205.
(defstruct Hooks
  (on-step (-> i64 i64)))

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

(define (main) : i64
  (let
    [h : (MutPtr Hooks)
      (unsafe
        (int->ptr 4096 : (MutPtr Hooks)))]
    (unsafe
      (set! (deref h).on-step leak))
    (with-scratch (go (mkf)))
    0))