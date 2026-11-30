;; #9090: nothing in `(Ops read-it)` constrains the struct's declared lifetime
;; `a`, since `read-it` owns its own. The binding's annotation chooses it, as
;; does the type of a place a `set!` writes.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) i64)))

(define (read-it [p : (& v i64)]) : i64
  (deref p))

(define (zero [_p : (& v i64)]) : i64
  0)

(define (main) : i64
  (let
    [one : i64 10]
    [two : i64 22]
    [three : i64 10]
    [ops : (Ops one) (Ops read-it)]
    [later : (Ops two) (Ops zero)]
    [elided : (Ops three)
      (Ops
        (lambda ([p : (& i64)]) : i64
          (deref p)))]
    (set! later (Ops read-it))
    (+ (ops.get (& one)) (+ (later.get (& two)) (elided.get (& three))))))