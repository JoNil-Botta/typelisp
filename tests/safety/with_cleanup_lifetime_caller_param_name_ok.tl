;; #8116 twin: an enclosing signature fixes a lifetime spelled like the
;; cleanup's formal; the declared cleanup's lifetime is still its own.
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

(define (run [unrelated : (& owner i64)]) : i64
  (let
    [payload : i64 (+ (deref unrelated) 6)]
    (begin
      (with ([resource (make-owner (& payload)) cleanup-borrowed-owner]) unit)
      (if (= cleanup-observed 7)
        42
        1))))

(define (main) : i64
  (let
    [one : i64 1]
    (run (& one))))