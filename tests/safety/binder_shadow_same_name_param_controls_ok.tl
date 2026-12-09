;; #8890: genuine incoming caller references and explicit local borrows stay
;; accepted even when a parameter or local shares the lifetime name.
(defstruct RefBox
  (:lifetimes a)
  (value (& a i64)))

(define (use-fixed-rev [cb : (-> (& x i64) unit)] [p : (& x i64)]) : unit
  (cb p))

(define (store-caller [a : i64] [p : (& a i64)] [b : (&mut a (RefBox a))]) : unit
  (let
    [r p]
    (set! b.value r)))

(define (read-local [a : i64] [p : (& a i64)]) : i64
  (let
    [r (& a a)]
    (+ a (deref r))))

(define (pass-caller-cb
  [keep : i64]
  [p : (& keep i64)]
  [sink : (-> (& keep i64) unit)]) : unit
  (sink p))

(define (pass-caller-cb-local
  [p : (& keep i64)]
  [sink : (-> (& keep i64) unit)]) : unit
  (let
    [keep : i64 5]
    (use-fixed-rev sink p)))

(define (main) : i64
  0)