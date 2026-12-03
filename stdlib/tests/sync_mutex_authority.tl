(import stdlib.sync)
(import stdlib.concurrency_registry as registry)
(import (sync.mutex i64) as mutex_i64)

(define (leases) : i64
  (let
    [stats : registry.ConcurrencyStats (registry.concurrency-stats)]
    stats.active-leases))

(define (live-authorities) : i64
  (let
    [stats : registry.ConcurrencyStats (registry.concurrency-stats)]
    stats.live-authorities))

(define (live-resources) : i64
  (let
    [stats : registry.ConcurrencyStats (registry.concurrency-stats)]
    stats.live-resources))

;: A shared token names the mutex but never holds the guard lease.
(define (stolen-token-cleanup-is-inert? [mutex : (& mutex mutex_i64.Mutex)]) : bool
  (let
    [words : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    (and
      (unsafe
        (mutex_i64.store-raw! mutex (&mut words) 0))
      (with
        ([guard (mutex_i64.lock mutex) mutex_i64.unlock])
        (let
          [before : i64 (leases)]
          (mutex_i64.unlock-grant
            (unsafe
              (sync.mutex-token-at (array-ref words 0))))
          (and (= before (leases)) (= (mutex_i64.add! guard 1) 43)))))))

(define (run [mutex : (& mutex mutex_i64.Mutex)]) : i64
  (let
    [first : i64
      (with
        ([guard (mutex_i64.lock mutex) mutex_i64.unlock])
        (mutex_i64.set! guard 17)
        (mutex_i64.add! guard 25))]
    [blocked : bool
      (with
        ([guard (mutex_i64.lock mutex) mutex_i64.unlock])
        (mutex_i64.close mutex))]
    [idle-leases : i64 (leases)]
    [forged-guard : i64
      (with
        ([guard (mutex_i64.lock mutex) mutex_i64.unlock])
        (mutex_i64.unlock-grant (box 99))
        (mutex_i64.get guard))]
    [stolen : bool (stolen-token-cleanup-is-inert? mutex)]
    [forged-close : bool
      (with
        ([forged (mutex_i64.empty) mutex_i64.release])
        (mutex_i64.close (& forged)))]
    [authorities-before-share : i64 (live-authorities)]
    [alias-code : i64
      (match (mutex_i64.share mutex)
        [(ShareErr) 1]
        [(Shared alias-owned)
          (with
            ([alias alias-owned mutex_i64.release])
            (let
              [value : i64
                (with
                  ([guard (mutex_i64.lock (& alias)) mutex_i64.unlock])
                  (mutex_i64.get guard))]
              [closed : bool (mutex_i64.close mutex)]
              [alias-close : bool (mutex_i64.close (& alias))]
              [alias-share-code : i64
                (match (mutex_i64.share (& alias))
                  [(ShareErr) 0]
                  [(Shared unexpected)
                    (mutex_i64.release unexpected)
                    1])]
              (cond
                [(not (= value 43)) 2]
                [(not closed) 3]
                [alias-close 4]
                [(not (= alias-share-code 0)) 5]
                [else 0])))])]
    (cond
      [(not (= first 42)) 2]
      [blocked 3]
      [(not (= idle-leases 0)) 4]
      [(not (= forged-guard 42)) 5]
      [(not stolen) 6]
      [forged-close 7]
      [(not (= alias-code 0)) (+ 10 alias-code)]
      [(not (= (leases) 0)) 8]
      [(> (live-authorities) authorities-before-share) 9]
      [else 42])))

;: A genuine authority of another family wrapped as a mutex handle names no
;: mutex: `close`, `share` and `store-raw!` refuse it, and the foreign resource
;: is untouched, so its own family can still close it and read its fields.
(define (wrong-family-refusals [mutex : (& mutex mutex_i64.Mutex)]) : i64
  (let
    [closed : bool (mutex_i64.close mutex)]
    [shared : bool
      (match (mutex_i64.share mutex)
        [(Shared other)
          (mutex_i64.release other)
          true]
        [(ShareErr) false])]
    [words : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [stored : bool
      (unsafe
        (mutex_i64.store-raw! mutex (&mut words) 0))]
    (cond [closed 1] [shared 2] [stored 3] [else 0])))

(define (wrong-family-reclaim [authority : (& registry.ConcurrencyAuthority)]) : i64
  (let
    [claim : registry.ConcurrencyClaim
      (unsafe
        (registry.concurrency-close
          authority
          registry.concurrency-family-semaphore
          2))]
    (if (and claim.ok (= claim.field0 11) (= claim.field1 22))
      0
      4)))

(define (wrong-family-code) : i64
  (match (unsafe
    (registry.concurrency-register
      registry.concurrency-family-semaphore
      2
      11
      22
      0
      0
      0
      0
      0))
    [(ConcurrencyShareErr) 5]
    [(ConcurrencyShared authority-owned)
      (with
        ([authority authority-owned registry.cleanup-concurrency-authority])
        (let
          [words : (__tl_dyn-array i64) (__tl_make-array i64 1)]
          (match (unsafe
            (registry.concurrency-share-token
              (& authority)
              registry.concurrency-family-semaphore))
            [(ConcurrencyTokenErr) 6]
            [(ConcurrencyToken token)
              (set!
                (array-ref words 0)
                (registry.concurrency-token-address (& token)))
              (with
                ([mutex
                    (unsafe
                      (mutex_i64.load-raw (& words) 0))
                    mutex_i64.release])
                (let
                  [refused : i64 (wrong-family-refusals (& mutex))]
                  (if (= refused 0)
                    (wrong-family-reclaim (& authority))
                    refused)))])))]))

(define (main) : i64
  (let
    [resources : i64 (live-resources)]
    [authorities : i64 (live-authorities)]
    [code : i64
      (match (mutex_i64.create 0)
        [(CreateErr _) 1]
        [(CreateOk mutex-owned)
          (with ([mutex mutex-owned mutex_i64.release]) (run (& mutex)))])]
    [wrong-family : i64 (wrong-family-code)]
    (cond
      [(not (= code 42)) code]
      [(not (= wrong-family 0)) (+ 30 wrong-family)]
      [(not (= (live-resources) resources)) 20]
      [(not (= (live-authorities) authorities)) 21]
      [(not (mutex_i64.create-initial-ok? 5)) 22]
      [(not (= (live-resources) resources)) 23]
      [else 42])))