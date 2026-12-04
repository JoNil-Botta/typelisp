(import stdlib.arena)
(import stdlib.sync)
(import (sync.channel String) as texts)
(import stdlib.thread)
(import stdlib.string)

(define sync-string-integration-count : i64
  48)

(defmacro (sync-string-integration-array-i64-addr [items : Expr]) : i64
  `(unsafe
    (cast (ptr->int (ptr-cast (__tl_array-data ,items) : (Ptr u8))) : i64)))

(define (sync-string-integration-addr->mut-i64 [addr : i64]) : (MutPtr i64)
  (unsafe
    (int->ptr (cast addr : u64) : (MutPtr i64))))

(define (sync-string-integration-read-i64 [addr : i64] [slot : i64]) : i64
  (unsafe
    (ptr-read
      (ptr-cast
        (ptr-offset (sync-string-integration-addr->mut-i64 addr) slot)
        : (Ptr i64)))))

(define (sync-string-integration-share-from-ctx [ctx : i64]) : texts.ShareResult
  (let
    [raw : (__tl_dyn-array i64) (__tl_make-array i64 (texts.raw-field-count))]
    [i : i64 0]
    (while (< i (texts.raw-field-count))
      (set! (array-ref raw i) (sync-string-integration-read-i64 ctx i))
      (set! i (+ i 1)))
    (unsafe
      (texts.load-raw (& raw) 0))))

(define (sync-string-integration-send-ok? [result : texts.SendResult]) : bool
  (match result
    [(SendOk) true]
    [(SendCommittedPoisoned) true]
    [(SendErr _ _) false]))

(define (sync-string-integration-recv-value-or
  [result : texts.RecvResult]
  [fallback : String]) : String
  (match result
    [(RecvOk value) value]
    [(RecvCommittedPoisoned value) value]
    [(RecvErr _) fallback]))

(define (sync-string-integration-message [index : i64]) : String
  (string.append "message:" (string.int->string index)))

(define (sync-string-integration-expected-sum [count : i64]) : i64
  (let
    [i : i64 0]
    [sum : i64 0]
    (while (< i count)
      (let
        [message : String (sync-string-integration-message i)]
        (set! sum (+ sum (string-length message)))
        (set! i (+ i 1))))
    sum))

(define (sync-string-integration-consumer [ctx : i64]) : i64
  (match (sync-string-integration-share-from-ctx ctx)
    [(ShareErr) -1]
    [(Shared channel-owned)
      (with
        ([channel channel-owned texts.release])
        (let
          [count : i64
            (sync-string-integration-read-i64 ctx (texts.raw-field-count))]
          [i : i64 0]
          [sum : i64 0]
          [ok : bool true]
          (while (and ok (< i count))
            (let
              [value : String
                (sync-string-integration-recv-value-or
                  (texts.recv (& channel))
                  "missing")]
              [expected : String (sync-string-integration-message i)]
              (if (string.eq value expected)
                (begin
                  (set! sum (+ sum (string-length value)))
                  (set! i (+ i 1)))
                (set! ok false))))
          (if ok
            sum
            -1)))]))

(define (sync-string-integration-join-code [result : thread.ThreadJoinResult]) : i64
  (match result
    [(ThreadJoinOk code) code]
    [(ThreadJoinErr _) -1]))

(define (sync-string-integration-pack-context!
  [ctx : (&mut ctx (__tl_dyn-array i64))]
  [channel : (& texts.Channel)]
  [count : i64]) : bool
  (set! (array-ref ctx (texts.raw-field-count)) count)
  (unsafe
    (texts.store-raw! channel ctx 0)))

;; The caller keeps its authority alive while workers import and use shares.
(define (sync-string-integration-run [channel : (& texts.Channel)]) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [ctx : (__tl_dyn-array i64)
      (__tl_make-array i64 (+ (texts.raw-field-count) 1))]
    [expected : i64
      (sync-string-integration-expected-sum sync-string-integration-count)]
    [sent : i64 0]
    [i : i64 0]
    [ok : bool true]
    (when
      (not
        (sync-string-integration-pack-context!
          (&mut ctx)
          channel
          sync-string-integration-count))
      (return
        (begin
          (texts.close channel)
          8)))
    (match (unsafe
      (thread.spawn
        sync-string-integration-consumer
        (sync-string-integration-array-i64-addr ctx)))
      [(ThreadSpawnErr _)
        (texts.close channel)
        2]
      [(ThreadSpawnOk worker)
        (while (and ok (< i sync-string-integration-count))
          (let
            [message-len : i64
              (string-length (sync-string-integration-message i))]
            [message-sent : bool
              (sync-string-integration-send-ok?
                (texts.send
                  channel
                  (in-arena owner (sync-string-integration-message i))))]
            (if message-sent
              (begin
                (set! sent (+ sent message-len))
                (set! i (+ i 1)))
              (set! ok false))))
        (let
          [worker-code : i64
            (sync-string-integration-join-code
              (unsafe
                (thread.join worker)))]
          [closed : bool (texts.close channel)]
          (cond
            [(not ok) 3]
            [(not closed) 4]
            [(not (= sent expected)) 5]
            [(not (= worker-code expected)) 6]
            [else 42]))])))

(define (main) : i64
  (match (texts.create 4)
    [(CreateErr _) 1]
    [(CreateOk channel-owned)
      (with
        ([channel channel-owned texts.release])
        (sync-string-integration-run (& channel)))]))