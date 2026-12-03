;; #8116 negative twin: a cleanup of another struct still mismatches.
(define cleanup-observed : i64
  0)

(define (read-on-close [view : (& owner i64)]) : unit
  (set! cleanup-observed (deref view)))

(defstruct BorrowedOwner
  (:lifetimes owner)
  (:cleanup cleanup-borrowed-owner)
  (view (& owner i64) (:cleanup read-on-close)))

(defstruct OtherOwner
  (:lifetimes owner)
  (:cleanup cleanup-other-owner)
  (view (& owner i64) (:cleanup read-on-close)))

(define (make-owner [view : (& source i64)]) : (BorrowedOwner source)
  (BorrowedOwner view))

(define (main) : i64
  (let
    [payload : i64 7]
    (begin
      (with ([resource (make-owner (& payload)) cleanup-other-owner]) unit)
      (if (= cleanup-observed 7)
        42
        1))))