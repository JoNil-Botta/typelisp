;; C281 precision: a match arm that returns makes no value, but the other arm's
;; callback still reaches the cast and stays E0205.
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

(define (pick [n : i64]) : i64
  (let
    [f
      (match n
        [0 (return 0)]
        [_ leak])]
    (let
      [_a : u64
        (unsafe
          (cast f : u64))]
      n)))

(define (main) : i64
  (pick 1)
  (with-scratch (go (mkf)))
  0)