;; C281 precision: a Box field behind a raw pointer cannot be borrowed either
;; (E0207), so no reference into raw storage escapes the borrow arm.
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

(defstruct Outer
  (boxed (Box Hooks)))

(define (put [r : (&mut Hooks)]) : unit
  (set! r.on-step leak))

(define (main) : i64
  (let
    [p : (MutPtr Outer)
      (unsafe
        (int->ptr 4096 : (MutPtr Outer)))]
    (put
      (unsafe
        (&mut (deref (deref p).boxed))))
    (with-scratch (go (mkf)))
    0))