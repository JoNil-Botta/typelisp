;; A captured lifetime-parameterized struct carries a local borrow out of its scope.
(defstruct View
  (:lifetimes r)
  (p (& r i64)))

(define (mk) : (-> i64)
  (let
    [n : i64 42]
    [v : (View n) (View (& n))]
    (lambda () : i64
      (deref v.p))))

(define (main) : i64
  ((mk)))