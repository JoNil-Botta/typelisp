(module with_cleanup_lifetime_dep)

;; Cleanup-owning borrowed aggregate for the #8116 imported-cleanup case: its
;; cleanup hooks are declared here and named from another module.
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

(define (observed) : i64
  cleanup-observed)