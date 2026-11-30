;; #9097: a boxed closure that reads through a captured reference; the place is a dotted field place.
(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (make [b : (& holder (RefBox keep))]) : (Box (-> i64))
  (box
    (lambda () : i64
      (deref b.value))))

(define (main) : i64
  0)