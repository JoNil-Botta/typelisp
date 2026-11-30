;; #9098: a function value fixed to the caller's `k` is no argument for a
;; parameter whose function type owns the lifetime.
(define (inner [cb : (-> (& o i64) (& o i64))]) : i64
  (let
    [x : i64 42]
    (deref (cb (& x)))))

(define (outer [keep : (& k i64)] [cb : (-> (& k i64) (& k i64))]) : i64
  (inner cb))

(define (main) : i64
  0)