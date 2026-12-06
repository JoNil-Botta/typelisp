(defstruct Holder
  (:lifetimes r)
  (item (& r i64)))

(define (read-holder [p : (& p (Holder r))]) : (in p (Holder r))
  (deref p))

(define (main) : i64
  (let
    [local : i64 42]
    [h (Holder (& local))]
    [alias (read-holder (& h)).item]
    (set! local 7)
    (deref alias)))