;; C281 precision: a ptr-read of untyped storage falls back to the pointer's
;; storage; the callback stored there stays E0205.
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

(define (main) : i64
  (let
    [cell : Hooks (Hooks leak)]
    [p
      (match 0
        [_
          (unsafe
            (ptr-addr-of cell))])]
    [_a : u64
      (unsafe
        (cast (ptr-read p).on-step : u64))]
    (with-scratch (go (mkf)))
    0))