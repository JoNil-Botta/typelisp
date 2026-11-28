;; A pinned owner outlives every imported worker handle. Snapshot membership
;; is checked in the registry before inspecting synchronization state.
(import stdlib.sync)
(import stdlib.thread)
(import stdlib.concurrency_registry as registry)
(import (sync.channel i64) as ch)

(define snapshot : (__tl_dyn-array i64)
  (__tl_make-array i64 2))

(define (lease-state) : registry.ConcurrencyLease
  (unsafe
    (registry.concurrency-lock!)
    (let
      [lease
        (registry.concurrency-locked-acquire
          (array-ref snapshot 0)
          (array-ref snapshot 1)
          (ch.family)
          7)]
      (registry.concurrency-unlock!)
      lease)))

(define (require [ok : bool]) : unit
  (unless ok (sync.abort 87)))

(define (inject [mask : i64]) : unit
  (let
    [lease (lease-state)]
    (require lease.ok)
    (unsafe
      (sync.atomic-i64-store! lease.field0 4 mask))
    (require
      (unsafe
        (registry.concurrency-release lease)))))

(define (verify-ring [head : i64] [tail : i64] [count : i64] [poison : i64]) : unit
  (let
    [lease (lease-state)]
    (require lease.ok)
    (require
      (=
        (unsafe
          (sync.read-i64 lease.field0 0))
        head))
    (require
      (=
        (unsafe
          (sync.read-i64 lease.field0 1))
        tail))
    (require
      (=
        (unsafe
          (sync.read-i64 lease.field0 2))
        count))
    (require
      (=
        (unsafe
          (sync.atomic-i64-load lease.field0 3))
        poison))
    (require
      (unsafe
        (registry.concurrency-release lease)))))

(define (rollback [channel : (& ch.Channel)]) : unit
  (require
    (unsafe
      (ch.store-raw! channel (&mut snapshot) 0)))
  (let
    [step : i64 1]
    (while (<= step 3)
      (inject (shl 1 step))
      (require
        (match (ch.send channel 99)
          [(SendErr _ _) true]
          [_ false]))
      (verify-ring 0 0 0 0)
      (+= step 1)))
  (require
    (match (ch.send channel 42)
      [(SendOk) true]
      [_ false]))
  (verify-ring 0 1 1 0)
  (let
    [step : i64 1]
    (while (<= step 3)
      (inject (shl 1 step))
      (require
        (match (ch.recv channel)
          [(RecvErr _) true]
          [_ false]))
      (verify-ring 0 1 1 0)
      (+= step 1)))
  (inject (shl 1 4))
  (require
    (match (ch.recv channel)
      [(RecvCommittedPoisoned n) (= n 42)]
      [_ false]))
  (verify-ring 1 1 0 1)
  (require (ch.close channel)))

(test
  channel-faults-before-and-after-transfer
  (match (ch.create 2)
    [(CreateErr _) (require false)]
    [(CreateOk channel) (rollback (& channel))]))

(define (receiver [_ctx : i64]) : i64
  (match (unsafe
    (ch.load-raw (& snapshot) 0))
    [(ShareErr) 1]
    [(Shared channel)
      (match (ch.recv (& channel))
        [(RecvErr _) 42]
        [_ 2])]))

(define (blocked-then-poisoned [channel : (& ch.Channel)]) : unit
  (require
    (unsafe
      (ch.store-raw! channel (&mut snapshot) 0)))
  (match (unsafe
    (thread.spawn receiver 0))
    [(ThreadSpawnErr _) (require false)]
    [(ThreadSpawnOk worker)
      (let
        [lease (lease-state)]
        (require lease.ok)
        (while (=
          (unsafe
            (sync.atomic-i64-load lease.field0 5))
          0)
          unit)
        (require
          (unsafe
            (registry.concurrency-release lease))))
      (require (not (ch.close channel)))
      ;; Post items succeeds before commit. Unlock fails. The receiver must
      ;; escape the busy mutex, release its items token and finish its lease.
      (inject (shl 1 4))
      (require
        (match (ch.send channel 23)
          [(SendCommittedPoisoned) true]
          [_ false]))
      (require
        (=
          (thread.join-result-value-or
            (unsafe
              (thread.join worker))
            -1)
          42))
      (verify-ring 0 1 1 1)
      (require (ch.close channel))]))

(test
  queued-message-and-blocked-receiver-after-unlock-failure
  (match (ch.create 2)
    [(CreateErr _) (require false)]
    [(CreateOk channel) (blocked-then-poisoned (& channel))]))

(test
  channel-poisons-on-failed-rollback
  (match (ch.create 2)
    [(CreateErr _) (require false)]
    [(CreateOk channel)
      (require
        (unsafe
          (ch.store-raw! (& channel) (&mut snapshot) 0)))
      (inject (bit-or (shl 1 2) (shl 1 5)))
      (require
        (match (ch.send (& channel) 42)
          [(SendErr _ _) true]
          [_ false]))
      (verify-ring 0 0 0 1)
      (require (ch.close (& channel)))]))

(import stdlib.arena)
(import stdlib.string)
(import (sync.channel String) as texts)

(define (inject-text [channel : (& texts.Channel)] [step : i64]) : unit
  (require
    (unsafe
      (texts.store-raw! channel (&mut snapshot) 0)))
  (unsafe
    (registry.concurrency-lock!))
  (let
    [lease
      (unsafe
        (registry.concurrency-locked-acquire
          (array-ref snapshot 0)
          (array-ref snapshot 1)
          (texts.family)
          7))]
    (unsafe
      (registry.concurrency-unlock!))
    (require lease.ok)
    (unsafe
      (sync.atomic-i64-store! lease.field0 4 (shl 1 step)))
    (require
      (unsafe
        (registry.concurrency-release lease)))))

(test
  channel-owned-precommit-return-and-committed-receive
  (let
    [owner : arena.Arena (arena.make-atomic)]
    (match (texts.create 1)
      [(CreateErr _) (require false)]
      [(CreateOk channel)
        (inject-text (& channel) 3)
        (match (texts.send
          (& channel)
          (in-arena owner (string.append "original" "-owner")))
          [(SendErr _ returned)
            (require (string.eq returned "original-owner"))
            (match (texts.send (& channel) returned)
              [(SendOk)
                (inject-text (& channel) 4)
                (match (texts.recv (& channel))
                  [(RecvCommittedPoisoned message)
                    (require (string.eq message "original-owner"))]
                  [_ (require false)])]
              [_ (require false)])]
          [_ (require false)])
        (require
          (match (texts.recv (& channel))
            [(RecvErr _) true]
            [_ false]))
        (require (texts.close (& channel)))])))