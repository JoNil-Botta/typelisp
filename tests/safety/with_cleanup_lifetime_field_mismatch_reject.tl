;; #8116 negative twin: a field's cleanup hook over another referent type
;; still mismatches.
(define (read-on-close [view : (& owner bool)]) : unit
  unit)

(defstruct BorrowedOwner
  (:lifetimes a)
  (:cleanup cleanup-borrowed-owner)
  (view (& a i64) (:cleanup read-on-close)))

(define (main) : i64
  42)