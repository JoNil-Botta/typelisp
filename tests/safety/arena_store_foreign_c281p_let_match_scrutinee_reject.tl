;; C281 precision: a let bound to a match value, read below the match's own
;; bindings, is walked with the later bindings set aside; the leak stays E0205.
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
    [n : i64 3]
    [h
      (match n
        [0 (Hooks leak)]
        [k (Hooks leak)])]
    [k : i64 4]
    (let
      [_a : u64
        (unsafe
          (cast h.on-step : u64))]
      unit)
    (with-scratch (go (mkf)))
    k))