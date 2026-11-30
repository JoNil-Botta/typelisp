;; #9090: function values another module names, for callable_binder_alpha_imported.
(defstruct Ops
  (get (-> (& a i64) i64)))

(define (read-it [p : (& v i64)]) : i64
  (deref p))

(define (id [p : (& i64)]) : (& i64)
  p)

(define (apply2 [cb : (-> (& o i64) i64)]) : i64
  (let
    [one : i64 20]
    [two : i64 22]
    (+ (cb (& one)) (cb (& two)))))

(define (use-fixed [p : (& k i64)] [cb : (-> (& k i64) i64)]) : i64
  (cb p))

(define (callit [_p : (& i64)] [cb : (-> (& i64) i64)]) : i64
  (let
    [w : i64 3]
    (cb (& w))))