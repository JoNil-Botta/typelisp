;; Spoofing `stdlib.atomic/AtomicI64Buffer` must not pass the Sync allowlist.
(module stdlib.atomic)

(import stdlib.arena)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct AtomicI64Buffer
  (a arena.Arena))

(define fake-buf : AtomicI64Buffer
  (AtomicI64Buffer (arena.make)))

(define (read-buf [_b : (& _b AtomicI64Buffer)]) : i64
  0)

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (read-buf (& fake-buf))))
    [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
    [(ti.I64SpawnErr _) 2]))