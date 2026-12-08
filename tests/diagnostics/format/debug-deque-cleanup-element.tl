(import stdlib.queue)

(define (cleanup-element-close [_value : i64]) : unit
  unit)

(defstruct CleanupElement
  (:cleanup cleanup-element-cleanup)
  (value i64 (:cleanup cleanup-element-close)))

(import (queue.deque CleanupElement) as cleanup_queue)

(define (main) : i64
  0)