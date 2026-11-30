;; #9090: a function that owns its lifetime stands for every choice of it, so
;; it converts to a function type fixed to one: a callback fixed to the
;; callee's `k`, and a binding fixed to the local `x`.
(define (use-fixed [p : (& k i64)] [cb : (-> (& k i64) i64)]) : i64
  (cb p))

(define (read-it [p : (& a i64)]) : i64
  (deref p))

(define (main) : i64
  (let
    [x : i64 20]
    [y : i64 22]
    [at-x : (-> (& x i64) i64) read-it]
    (+ (at-x (& x)) (use-fixed (& y) read-it))))