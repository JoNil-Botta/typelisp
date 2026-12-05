(import stdlib.sync)
(import (sync.channel i64) as channel_i64)
(import stdlib.thread)

(define sync-integration-count : i64
  64)

(defmacro (sync-integration-array-i64-addr [items : Expr]) : i64
  `(unsafe
    (cast (ptr->int (ptr-cast (__tl_array-data ,items) : (Ptr u8))) : i64)))

(define (sync-integration-addr->mut-i64 [addr : i64]) : (MutPtr i64)
  (unsafe
    (int->ptr (cast addr : u64) : (MutPtr i64))))

(define (sync-integration-read-i64 [addr : i64] [slot : i64]) : i64
  (unsafe
    (ptr-read
      (ptr-cast
        (ptr-offset (sync-integration-addr->mut-i64 addr) slot)
        : (Ptr i64)))))

(define (sync-integration-share-from-ctx [ctx : i64]) : channel_i64.ShareResult
  (let
    [raw : (__tl_dyn-array i64)
      (__tl_make-array i64 (channel_i64.raw-field-count))]
    [i : i64 0]
    (while (< i (channel_i64.raw-field-count))
      (set! (array-ref raw i) (sync-integration-read-i64 ctx i))
      (set! i (+ i 1)))
    (unsafe
      (channel_i64.load-raw (& raw) 0))))

(define (sync-integration-send-ok? [result : channel_i64.SendResult]) : bool
  (match result
    [(SendOk) true]
    [(SendCommittedPoisoned) true]
    [(SendErr _ _) false]))

(define (sync-integration-recv-value-or
  [result : channel_i64.RecvResult]
  [fallback : i64]) : i64
  (match result
    [(RecvOk value) value]
    [(RecvCommittedPoisoned value) value]
    [(RecvErr _) fallback]))

(define (sync-integration-sum [base : i64] [count : i64]) : i64
  (let
    [i : i64 0]
    [sum : i64 0]
    (while (< i count)
      (set! sum (+ sum (+ base i)))
      (set! i (+ i 1)))
    sum))

(define (sync-integration-producer [ctx : i64]) : i64
  (match (sync-integration-share-from-ctx ctx)
    [(ShareErr) -1]
    [(Shared channel-owned)
      (with
        ([channel channel-owned channel_i64.release])
        (let
          [base : i64
            (sync-integration-read-i64 ctx (channel_i64.raw-field-count))]
          [count : i64
            (sync-integration-read-i64 ctx (+ (channel_i64.raw-field-count) 1))]
          [i : i64 0]
          [sum : i64 0]
          [ok : bool true]
          (while (and ok (< i count))
            (let
              [value : i64 (+ base i)]
              (if (sync-integration-send-ok?
                (channel_i64.send (& channel) value))
                (begin
                  (set! sum (+ sum value))
                  (set! i (+ i 1)))
                (set! ok false))))
          (if ok
            sum
            -1)))]))

(define (sync-integration-join-code [result : thread.ThreadJoinResult]) : i64
  (match result
    [(ThreadJoinOk code) code]
    [(ThreadJoinErr _) -1]))

(define (sync-integration-pack-context!
  [ctx : (&mut ctx (__tl_dyn-array i64))]
  [channel : (& channel_i64.Channel)]
  [base : i64]
  [count : i64]) : bool
  (set! (array-ref ctx (channel_i64.raw-field-count)) base)
  (set! (array-ref ctx (+ (channel_i64.raw-field-count) 1)) count)
  (unsafe
    (channel_i64.store-raw! channel ctx 0)))

(define (sync-integration-receive-sum
  [channel : (& channel_i64.Channel)]
  [count : i64]) : i64
  (let
    [i : i64 0]
    [sum : i64 0]
    [ok : bool true]
    (while (and ok (< i count))
      (let
        [value : i64
          (sync-integration-recv-value-or (channel_i64.recv channel) -1)]
        (if (< value 0)
          (set! ok false)
          (begin
            (set! sum (+ sum value))
            (set! i (+ i 1))))))
    (if ok
      sum
      -1)))

(define (sync-integration-finish
  [channel : (& channel_i64.Channel)]
  [a : thread.Thread]
  [b : thread.Thread]) : i64
  (let
    [received : i64
      (sync-integration-receive-sum channel (* sync-integration-count 2))]
    [a-code : i64
      (sync-integration-join-code
        (unsafe
          (thread.join a)))]
    [b-code : i64
      (sync-integration-join-code
        (unsafe
          (thread.join b)))]
    [a-expected : i64 (sync-integration-sum 100 sync-integration-count)]
    [b-expected : i64 (sync-integration-sum 1000 sync-integration-count)]
    [closed : bool (channel_i64.close channel)]
    (cond
      [(not closed) 2]
      [(not (= a-code a-expected)) 3]
      [(not (= b-code b-expected)) 4]
      [(not (= received (+ a-expected b-expected))) 5]
      [else 42])))

;; The caller keeps its authority alive while workers import and use shares.
(define (sync-integration-run [channel : (& channel_i64.Channel)]) : i64
  (let
    [ctx-a : (__tl_dyn-array i64)
      (__tl_make-array i64 (+ (channel_i64.raw-field-count) 2))]
    [ctx-b : (__tl_dyn-array i64)
      (__tl_make-array i64 (+ (channel_i64.raw-field-count) 2))]
    (when
      (not
        (and
          (sync-integration-pack-context!
            (&mut ctx-a)
            channel
            100
            sync-integration-count)
          (sync-integration-pack-context!
            (&mut ctx-b)
            channel
            1000
            sync-integration-count)))
      (return
        (begin
          (channel_i64.close channel)
          8)))
    (match (unsafe
      (thread.spawn
        sync-integration-producer
        (sync-integration-array-i64-addr ctx-a)))
      [(ThreadSpawnErr _)
        (channel_i64.close channel)
        6]
      [(ThreadSpawnOk a)
        (match (unsafe
          (thread.spawn
            sync-integration-producer
            (sync-integration-array-i64-addr ctx-b)))
          [(ThreadSpawnErr _)
            (sync-integration-receive-sum channel sync-integration-count)
            (let
              [_joined
                (unsafe
                  (thread.join a))]
              (channel_i64.close channel)
              7)]
          [(ThreadSpawnOk b) (sync-integration-finish channel a b)])])))

(define (sync-integration-zero-snapshot-rejected?) : bool
  (let
    [count : i64 (channel_i64.raw-field-count)]
    [raw : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    (match (unsafe
      (channel_i64.load-raw (& raw) 0))
      [(ShareErr) true]
      [(Shared unexpected)
        (channel_i64.release unexpected)
        false])))

(define (main) : i64
  (if (sync-integration-zero-snapshot-rejected?)
    (match (channel_i64.create 8)
      [(CreateErr _) 1]
      [(CreateOk channel-owned)
        (with
          ([channel channel-owned channel_i64.release])
          (sync-integration-run (& channel)))])
    8))