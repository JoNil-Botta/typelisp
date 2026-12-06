(defstruct Holder
  (:lifetimes r)
  (item (& r i64)))

(define (read-holder [p : (& p (Holder r))]) : (in p (Holder r))
  (deref p))

(define (escape [_outer : (& p i64)]) : (& p i64)
  (let
    [local : i64 42]
    [h (Holder (& local))]
    (read-holder (& h)).item))

(define (main) : i64
  42)