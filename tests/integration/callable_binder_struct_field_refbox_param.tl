;; #9090: the struct lifetime reaches the field's function type through a
;; reference-carrying struct parameter and result. The annotation chooses it.
(defstruct RefBox
  (:lifetimes a)
  (value (& a i64)))

(defstruct Use
  (:lifetimes a)
  (f (-> (RefBox a) i64)))

(defstruct Pick
  (:lifetimes a)
  (f (-> (RefBox a) (& a i64))))

(define (open [b : (RefBox q)]) : i64
  (deref b.value))

(define (inner [b : (RefBox q)]) : (& q i64)
  b.value)

(define (main) : i64
  (let
    [one : i64 20]
    [two : i64 22]
    [use : (Use one) (Use open)]
    [pick : (Pick two) (Pick inner)]
    (+ (use.f (RefBox (& one))) (deref (pick.f (RefBox (& two)))))))