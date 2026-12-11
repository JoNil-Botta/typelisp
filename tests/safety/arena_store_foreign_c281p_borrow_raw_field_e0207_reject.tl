;; C281 precision: the foreign walk's borrow arm follows only extern-data roots
;; because a reference made through a raw-pointer deref is rejected (E0207).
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
  (inner Hooks))

(define (put [r : (&mut Hooks)]) : unit
  (set! r.on-step leak))

(define (main) : i64
  (let
    [p : (MutPtr Outer)
      (unsafe
        (int->ptr 4096 : (MutPtr Outer)))]
    (put
      (unsafe
        (&mut (deref p).inner)))
    (with-scratch (go (mkf)))
    0))