;; Raw round trips import a new checked authority while the source is live.
(import stdlib.arena)
(import stdlib.sync)
(import (sync.channel i64) as channel_i64)
(import (sync.channel i64) as channel_i64_again)
(import (sync.mutex i64) as mutex_i64)
(import (sync.mutex i64) as mutex_i64_again)
(import stdlib.str_cat)
(import stdlib.string)

(defstruct Pair
  (left i64)
  (right i64))

(import (sync.channel Pair) as pairs)
(import (sync.channel String) as texts)

(define (sync-api-create-rejects-invalid?) : bool
  (and
    (match (channel_i64.create 0)
      [(CreateErr _) true]
      [(CreateOk channel-owned)
        (with
          ([channel channel-owned channel_i64.release])
          (channel_i64.close (& channel))
          false)])
    (match (channel_i64.create (+ (channel_i64.max-capacity) 1))
      [(CreateErr _) true]
      [(CreateOk channel-owned)
        (with
          ([channel channel-owned channel_i64.release])
          (channel_i64.close (& channel))
          false)])
    (match (texts.create 0)
      [(CreateErr _) true]
      [(CreateOk channel-owned)
        (with
          ([channel channel-owned texts.release])
          (texts.close (& channel))
          false)])
    (match (texts.create (+ (texts.max-capacity) 1))
      [(CreateErr _) true]
      [(CreateOk channel-owned)
        (with
          ([channel channel-owned texts.release])
          (texts.close (& channel))
          false)])))

(define (sync-api-duplicate-channel-score
  [_channel : (& channel_i64_again.Channel)]) : i64
  (if (= (channel_i64_again.raw-field-count) (channel_i64.raw-field-count))
    42
    0))

(define (sync-api-send-ok? [result : channel_i64.SendResult]) : bool
  (match result
    [(channel_i64.SendOk) true]
    [(channel_i64.SendCommittedPoisoned) true]
    [(channel_i64.SendErr _ _) false]))

(define (sync-api-recv-or [result : channel_i64.RecvResult] [fallback : i64]) : i64
  (match result
    [(channel_i64.RecvOk value) value]
    [(channel_i64.RecvCommittedPoisoned value) value]
    [(channel_i64.RecvErr _) fallback]))

(define (sync-api-run-channel [channel : (& channel_i64.Channel)]) : i64
  (let
    [packed : (__tl_dyn-array i64)
      (__tl_make-array i64 (channel_i64.raw-field-count))]
    (if (unsafe
      (channel_i64.store-raw! channel (&mut packed) 0))
      (match (unsafe
        (channel_i64.load-raw (& packed) 0))
        [(channel_i64.ShareErr) 2]
        [(channel_i64.Shared loaded-owned)
          (with
            ([loaded loaded-owned channel_i64.release])
            (let
              [send-a : bool
                (sync-api-send-ok? (channel_i64.send (& loaded) 11))]
              [send-b : bool
                (sync-api-send-ok? (channel_i64.send (& loaded) 31))]
              [first : i64 (sync-api-recv-or (channel_i64.recv (& loaded)) -1)]
              [send-c : bool
                (sync-api-send-ok? (channel_i64.send (& loaded) 43))]
              [second : i64 (sync-api-recv-or (channel_i64.recv (& loaded)) -1)]
              [third : i64 (sync-api-recv-or (channel_i64.recv (& loaded)) -1)]
              [dedup : i64 (sync-api-duplicate-channel-score (& loaded))]
              [closed : bool (channel_i64.close (& loaded))]
              (if (and
                send-a
                send-b
                send-c
                closed
                (= dedup 42)
                (= first 11)
                (= second 31)
                (= third 43))
                42
                2)))])
      2)))

(define (sync-api-pair-sum [value : Pair]) : i64
  (+ value.left value.right))

(define (sync-api-pair-send-ok? [result : pairs.SendResult]) : bool
  (match result
    [(pairs.SendOk) true]
    [(pairs.SendCommittedPoisoned) true]
    [(pairs.SendErr _ _) false]))

(define (sync-api-pair-recv-or [result : pairs.RecvResult] [fallback : Pair]) : Pair
  (match result
    [(pairs.RecvOk value) value]
    [(pairs.RecvCommittedPoisoned value) value]
    [(pairs.RecvErr _) fallback]))

(define (sync-api-run-pair-channel [channel : (& pairs.Channel)]) : i64
  (let
    [packed : (__tl_dyn-array i64)
      (__tl_make-array i64 (pairs.raw-field-count))]
    (if (unsafe
      (pairs.store-raw! channel (&mut packed) 0))
      (match (unsafe
        (pairs.load-raw (& packed) 0))
        [(pairs.ShareErr) 8]
        [(pairs.Shared loaded-owned)
          (with
            ([loaded loaded-owned pairs.release])
            (let
              [first-msg : Pair (Pair 5 7)]
              [second-msg : Pair (Pair 11 13)]
              [third-msg : Pair (Pair 17 19)]
              [send-a : bool
                (sync-api-pair-send-ok? (pairs.send (& loaded) first-msg))]
              [send-b : bool
                (sync-api-pair-send-ok? (pairs.send (& loaded) second-msg))]
              [first : Pair
                (sync-api-pair-recv-or (pairs.recv (& loaded)) (Pair -1 -1))]
              [send-c : bool
                (sync-api-pair-send-ok? (pairs.send (& loaded) third-msg))]
              [second : Pair
                (sync-api-pair-recv-or (pairs.recv (& loaded)) (Pair -1 -1))]
              [third : Pair
                (sync-api-pair-recv-or (pairs.recv (& loaded)) (Pair -1 -1))]
              [closed : bool (pairs.close (& loaded))]
              (if (and
                send-a
                send-b
                send-c
                closed
                (= (sync-api-pair-sum first) 12)
                (= (sync-api-pair-sum second) 24)
                (= (sync-api-pair-sum third) 36))
                42
                8)))])
      8)))

(define (sync-api-string-send-ok? [result : texts.SendResult]) : bool
  (match result
    [(texts.SendOk) true]
    [(texts.SendCommittedPoisoned) true]
    [(texts.SendErr _ _) false]))

(define (sync-api-string-recv-or
  [result : texts.RecvResult]
  [fallback : String]) : String
  (match result
    [(texts.RecvOk value) value]
    [(texts.RecvCommittedPoisoned value) value]
    [(texts.RecvErr _) fallback]))

(define (sync-api-run-string-channel [channel : (& texts.Channel)]) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [packed : (__tl_dyn-array i64)
      (__tl_make-array i64 (texts.raw-field-count))]
    (if (unsafe
      (texts.store-raw! channel (&mut packed) 0))
      (match (unsafe
        (texts.load-raw (& packed) 0))
        [(texts.ShareErr) 9]
        [(texts.Shared loaded-owned)
          (with
            ([loaded loaded-owned texts.release])
            (let
              [send-a : bool
                (sync-api-string-send-ok?
                  (texts.send
                    (& loaded)
                    (in-arena owner (str_cat.str-cat "alpha" ":one"))))]
              [send-b : bool
                (sync-api-string-send-ok?
                  (texts.send
                    (& loaded)
                    (in-arena owner (str_cat.str-cat "beta" ":two"))))]
              [first : String
                (sync-api-string-recv-or (texts.recv (& loaded)) "missing")]
              [send-c : bool
                (sync-api-string-send-ok?
                  (texts.send
                    (& loaded)
                    (in-arena owner (str_cat.str-cat "gamma" ":three"))))]
              [second : String
                (sync-api-string-recv-or (texts.recv (& loaded)) "missing")]
              [third : String
                (sync-api-string-recv-or (texts.recv (& loaded)) "missing")]
              [closed : bool (texts.close (& loaded))]
              (if (and
                send-a
                send-b
                send-c
                closed
                (string.eq first "alpha:one")
                (string.eq second "beta:two")
                (string.eq third "gamma:three"))
                42
                9)))])
      9)))

(define (sync-api-duplicate-mutex-score
  [_mutex : (& mutex mutex_i64_again.Mutex)]) : i64
  (if (= (mutex_i64_again.raw-field-count) (mutex_i64.raw-field-count))
    42
    0))

;: A raw round trip issues a second handle for the same mutex; closing through
;: the original revokes it.
(define (sync-api-run-mutex [mutex : (& mutex mutex_i64.Mutex)]) : i64
  (let
    [packed : (__tl_dyn-array i64)
      (__tl_make-array i64 (mutex_i64.raw-field-count))]
    [stored : bool
      (unsafe
        (mutex_i64.store-raw! mutex (&mut packed) 0))]
    (with
      ([loaded
          (unsafe
            (mutex_i64.load-raw packed 0))
          mutex_i64.release])
      (let
        [first : i64
          (with
            ([guard (mutex_i64.lock (& loaded)) mutex_i64.unlock])
            (mutex_i64.set! guard 17)
            (mutex_i64.add! guard 25))]
        [second : i64
          (with
            ([guard (mutex_i64.lock (& loaded)) mutex_i64.unlock])
            (mutex_i64.get guard))]
        [live-close-code : i64
          (with
            ([guard (mutex_i64.lock (& loaded)) mutex_i64.unlock])
            (let
              [blocked-close : bool (mutex_i64.close mutex)]
              [after : i64 (mutex_i64.add! guard 1)]
              (if (not blocked-close)
                (if (= after 43)
                  42
                  6)
                6)))]
        [third : i64
          (with
            ([guard (mutex_i64.lock mutex) mutex_i64.unlock])
            (mutex_i64.get guard))]
        [dedup : i64 (sync-api-duplicate-mutex-score (& loaded))]
        [closed : bool (mutex_i64.close mutex)]
        [closed-again : bool (mutex_i64.close (& loaded))]
        (if (and
          stored
          closed
          (not closed-again)
          (= dedup 42)
          (= first 42)
          (= second 42)
          (= live-close-code 42)
          (= third 43))
          42
          4)))))

(define (sync-api-close-fresh-mutex?) : bool
  (with
    ([mutex (mutex_i64.create-initial-or 9 (mutex_i64.empty)) mutex_i64.release])
    (let
      [closed : bool (mutex_i64.close (& mutex))]
      [closed-again : bool (mutex_i64.close (& mutex))]
      (and closed (not closed-again)))))

(define (sync-api-run-mutex-create) : i64
  (match (mutex_i64.create 5)
    [(CreateErr _) 5]
    [(CreateOk mutex-owned)
      (with
        ([mutex mutex-owned mutex_i64.release])
        (sync-api-run-mutex (& mutex)))]))

(define (sync-api-run-pair-create) : i64
  (match (pairs.create 2)
    [(pairs.CreateErr _) 8]
    [(pairs.CreateOk channel-owned)
      (with
        ([channel channel-owned pairs.release])
        (let
          [code : i64 (sync-api-run-pair-channel (& channel))]
          (if (= code 42)
            (sync-api-run-string-create)
            code)))]))

(define (sync-api-run-string-create) : i64
  (match (texts.create 2)
    [(texts.CreateErr _) 9]
    [(texts.CreateOk channel-owned)
      (with
        ([channel channel-owned texts.release])
        (let
          [code : i64 (sync-api-run-string-channel (& channel))]
          (if (= code 42)
            (sync-api-run-mutex-create)
            code)))]))

(define (sync-api-run-channel-create) : i64
  (match (channel_i64.create 2)
    [(channel_i64.CreateErr _) 2]
    [(channel_i64.CreateOk channel-owned)
      (with
        ([channel channel-owned channel_i64.release])
        (let
          [code : i64 (sync-api-run-channel (& channel))]
          (if (= code 42)
            (sync-api-run-pair-create)
            code)))]))

(define (main) : i64
  (cond
    [(not (sync-api-create-rejects-invalid?)) 1]
    [(not (sync-api-close-fresh-mutex?)) 7]
    [else (sync-api-run-channel-create)]))