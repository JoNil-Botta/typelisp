(import stdlib.debug)
(import stdlib.format)

(defstruct Item
  (:lifetimes a)
  (n (& a i64)))

(define (show [v : (Item a)]) : String
  (format.format "{:?}" v))

(define (main) : i64
  42)