;; Spoofing `stdlib.sync.mutex.generated.* / Mutex` must not pass the Sync allowlist.
(module stdlib.sync.mutex.generated.spoof)

(import stdlib.arena)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Mutex
  (a arena.Arena))

(define fake-mu : Mutex
  (Mutex (arena.make)))

(define (read-mu [_m : (& _m Mutex)]) : i64
  0)

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (read-mu (& fake-mu))))
    [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
    [(ti.I64SpawnErr _) 2]))