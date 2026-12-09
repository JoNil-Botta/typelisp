;; Code outside stdlib/atomic cannot wrap its own array as an atomic buffer and
;; keep a plain alias to the storage (#10968).
(import stdlib.atomic)

(define (main) : i64
  (let
    [items (atomic.AtomicI32Buffer (__tl_make-array i32 1))]
    (atomic.atomic-i32-add! (& items) 0 (cast 1 : i32))
    (cast (atomic.atomic-i32-load (& items) 0) : i64)))
