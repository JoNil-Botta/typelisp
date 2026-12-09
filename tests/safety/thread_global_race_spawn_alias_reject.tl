;; Taking a safe thread spawn function as a bare value is rejected so captures
;; and global accesses cannot bypass direct-call checking.
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [spawn-fn ti.spawn]
    (match (spawn-fn
      (lambda () : i64
        42))
      [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
      [(ti.I64SpawnErr _) 2])))