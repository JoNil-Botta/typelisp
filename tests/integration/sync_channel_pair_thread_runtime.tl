(import stdlib.sync)
(import stdlib.thread)

(defstruct Pair
  (left i64)
  (right i64))

(import (sync.channel Pair) as pairs)

(define sync-pair-integration-count : i64
  64)

(defmacro (sync-pair-integration-array-i64-addr [items : Expr]) : i64
  `(unsafe
    (cast (ptr->int (ptr-cast (__tl_array-data ,items) : (Ptr u8))) : i64)))

(define (sync-pair-integration-addr->mut-i64 [addr : i64]) : (MutPtr i64)
  (unsafe
    (int->ptr (cast addr : u64) : (MutPtr i64))))

(define (sync-pair-integration-read-i64 [addr : i64] [slot : i64]) : i64
  (unsafe
    (ptr-read
      (ptr-cast
        (ptr-offset (sync-pair-integration-addr->mut-i64 addr) slot)
        : (Ptr i64)))))

(define (sync-pair-integration-share-from-ctx [ctx : i64]) : pairs.ShareResult
  (let
    [raw : (__tl_dyn-array i64) (__tl_make-array i64 (pairs.raw-field-count))]
    [i : i64 0]
    (while (< i (pairs.raw-field-count))
      (set! (array-ref raw i) (sync-pair-integration-read-i64 ctx i))
      (set! i (+ i 1)))
    (unsafe
      (pairs.load-raw (& raw) 0))))

(define (sync-pair-integration-send-ok? [result : pairs.SendResult]) : bool
  (match result
    [(SendOk) true]
    [(SendCommittedPoisoned) true]
    [(SendErr _ _) false]))

(define (sync-pair-integration-recv-value-or
  [result : pairs.RecvResult]
  [fallback : Pair]) : Pair
  (match result
    [(RecvOk value) value]
    [(RecvCommittedPoisoned value) value]
    [(RecvErr _) fallback]))

(define (sync-pair-integration-message-sum [value : Pair]) : i64
  (+ value.left value.right))

(define (sync-pair-integration-sum [base : i64] [count : i64]) : i64
  (let
    [i : i64 0]
    [sum : i64 0]
    (while (< i count)
      (set! sum (+ sum (+ (+ base i) i)))
      (set! i (+ i 1)))
    sum))

(define (sync-pair-integration-producer [ctx : i64]) : i64
  (match (sync-pair-integration-share-from-ctx ctx)
    [(ShareErr) -1]
    [(Shared channel-owned)
      (with
        ([channel channel-owned pairs.release])
        (let
          [base : i64
            (sync-pair-integration-read-i64 ctx (pairs.raw-field-count))]
          [count : i64
            (sync-pair-integration-read-i64 ctx (+ (pairs.raw-field-count) 1))]
          [i : i64 0]
          [sum : i64 0]
          [ok : bool true]
          (while (and ok (< i count))
            (let
              [message : Pair (Pair (+ base i) i)]
              [value : i64 (sync-pair-integration-message-sum message)]
              (if (sync-pair-integration-send-ok?
                (pairs.send (& channel) message))
                (begin
                  (set! sum (+ sum value))
                  (set! i (+ i 1)))
                (set! ok false))))
          (if ok
            sum
            -1)))]))

(define (sync-pair-integration-join-code [result : thread.ThreadJoinResult]) : i64
  (match result
    [(ThreadJoinOk code) code]
    [(ThreadJoinErr _) -1]))

(define (sync-pair-integration-pack-context!
  [ctx : (&mut ctx (__tl_dyn-array i64))]
  [channel : (& pairs.Channel)]
  [base : i64]
  [count : i64]) : bool
  (set! (array-ref ctx (pairs.raw-field-count)) base)
  (set! (array-ref ctx (+ (pairs.raw-field-count) 1)) count)
  (unsafe
    (pairs.store-raw! channel ctx 0)))

(define (sync-pair-integration-receive-sum
  [channel : (& pairs.Channel)]
  [count : i64]) : i64
  (let
    [i : i64 0]
    [sum : i64 0]
    [ok : bool true]
    (while (and ok (< i count))
      (let
        [value : Pair
          (sync-pair-integration-recv-value-or
            (pairs.recv channel)
            (Pair -1 -1))]
        [message-sum : i64 (sync-pair-integration-message-sum value)]
        (if (< message-sum 0)
          (set! ok false)
          (begin
            (set! sum (+ sum message-sum))
            (set! i (+ i 1))))))
    (if ok
      sum
      -1)))

(define (sync-pair-integration-finish
  [channel : (& pairs.Channel)]
  [a : thread.Thread]
  [b : thread.Thread]) : i64
  (let
    [received : i64
      (sync-pair-integration-receive-sum
        channel
        (* sync-pair-integration-count 2))]
    [a-code : i64
      (sync-pair-integration-join-code
        (unsafe
          (thread.join a)))]
    [b-code : i64
      (sync-pair-integration-join-code
        (unsafe
          (thread.join b)))]
    [a-expected : i64
      (sync-pair-integration-sum 100 sync-pair-integration-count)]
    [b-expected : i64
      (sync-pair-integration-sum 1000 sync-pair-integration-count)]
    [closed : bool (pairs.close channel)]
    (cond
      [(not closed) 2]
      [(not (= a-code a-expected)) 3]
      [(not (= b-code b-expected)) 4]
      [(not (= received (+ a-expected b-expected))) 5]
      [else 42])))

;; The caller keeps its authority alive while workers import and use shares.
(define (sync-pair-integration-run [channel : (& pairs.Channel)]) : i64
  (let
    [ctx-a : (__tl_dyn-array i64)
      (__tl_make-array i64 (+ (pairs.raw-field-count) 2))]
    [ctx-b : (__tl_dyn-array i64)
      (__tl_make-array i64 (+ (pairs.raw-field-count) 2))]
    (when
      (not
        (and
          (sync-pair-integration-pack-context!
            (&mut ctx-a)
            channel
            100
            sync-pair-integration-count)
          (sync-pair-integration-pack-context!
            (&mut ctx-b)
            channel
            1000
            sync-pair-integration-count)))
      (return
        (begin
          (pairs.close channel)
          8)))
    (match (unsafe
      (thread.spawn
        sync-pair-integration-producer
        (sync-pair-integration-array-i64-addr ctx-a)))
      [(ThreadSpawnErr _)
        (pairs.close channel)
        6]
      [(ThreadSpawnOk a)
        (match (unsafe
          (thread.spawn
            sync-pair-integration-producer
            (sync-pair-integration-array-i64-addr ctx-b)))
          [(ThreadSpawnErr _)
            (sync-pair-integration-receive-sum
              channel
              sync-pair-integration-count)
            (let
              [_joined
                (unsafe
                  (thread.join a))]
              (pairs.close channel)
              7)]
          [(ThreadSpawnOk b) (sync-pair-integration-finish channel a b)])])))

(define (main) : i64
  (match (pairs.create 8)
    [(CreateErr _) 1]
    [(CreateOk channel-owned)
      (with
        ([channel channel-owned pairs.release])
        (sync-pair-integration-run (& channel)))]))