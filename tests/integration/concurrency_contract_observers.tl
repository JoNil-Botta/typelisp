(import stdlib.atomic)
(import stdlib.thread)
(import (thread.handle i64) as worker)

(define (poll-then-join?) : bool
  (match (worker.spawn
    (lambda () : i64
      42))
    [(worker.I64SpawnErr _) false]
    [(worker.I64SpawnOk task)
      (let
        [observed : bool
          (match (worker.wait-for (& task) 0)
            [(thread.ThreadWaitReady) true]
            [(thread.ThreadWaitTimedOut) true]
            [(thread.ThreadWaitErr _) false])]
        [joined : i64 (worker.join-value-or (worker.join task) -1)]
        (and observed (= joined 42)))]))

;; One issuer, one available permit, and one close after semaphore use.
(define (semaphore-round-trip?) : bool
  (match (unsafe
    (thread.semaphore-create 1))
    [(thread.ThreadSemaphoreErr _) false]
    [(thread.ThreadSemaphoreOk sem)
      (let
        [waited : bool
          (unsafe
            (thread.semaphore-wait sem))]
        [posted : bool
          (unsafe
            (thread.semaphore-post sem))]
        [closed : bool
          (unsafe
            (thread.semaphore-close sem))]
        (and waited posted closed))]))

(define (main) : i64
  (let
    [empty32 (atomic.i32-buffer 0)]
    [full32 (atomic.i32-buffer 3)]
    [empty64 (atomic.i64-buffer 0)]
    [full64 (atomic.i64-buffer 5)]
    (if (and
      (poll-then-join?)
      (semaphore-round-trip?)
      (= (atomic.i32-buffer-length (& full32)) 3)
      (= (atomic.i32-buffer-length (& empty32)) 0)
      (= (atomic.i64-buffer-length (& full64)) 5)
      (= (atomic.i64-buffer-length (& empty64)) 0)
      (= (thread.join-result-value-or (thread.ThreadJoinOk 0) 7) 0)
      (= (thread.join-result-value-or (thread.ThreadJoinErr "unavailable") 7) 7)
      (= (worker.join-value-or (worker.I64JoinOk 0) 9) 0)
      (= (worker.join-value-or (worker.I64JoinErr "unavailable") 9) 9))
      42
      1)))