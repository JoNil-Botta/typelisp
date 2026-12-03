;; #8116: the generated cleanup's lifetime `owner` is its own; it is chosen
;; from the resource, whatever the borrowed local is called.
(define cleanup-observed : i64
  0)

(define (read-on-close [view : (& owner i64)]) : unit
  (set! cleanup-observed (deref view)))

(defstruct BorrowedOwner
  (:lifetimes owner)
  (:cleanup cleanup-borrowed-owner)
  (view (& owner i64) (:cleanup read-on-close)))

(define (make-owner [view : (& source i64)]) : (BorrowedOwner source)
  (BorrowedOwner view))

(define (main) : i64
  (let
    [payload : i64 7]
    (begin
      (with ([resource (make-owner (& payload)) cleanup-borrowed-owner]) unit)
      (if (= cleanup-observed 7)
        42
        1))))