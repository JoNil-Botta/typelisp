;; An element read through a borrowed struct keeps the borrow's region when the
;; element holds a reference, unlike a plain Copy element (#8693).
(defstruct View
  (:lifetimes a)
  (n i64)
  (r (& a i64)))

(defstruct Store
  (:lifetimes a)
  (items (__tl_dyn-array (View a))))

(defenum Result
  (:lifetimes a)
  (Row (View a)))

; Must fail: the element carries the borrow of `store`.
(define (read-row [store : (& s (Store a))]) : (Result a)
  (Row (array-ref store.items 0)))

(define (main) : i64
  0)