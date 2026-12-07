;; Raw test contexts are live parent-owned i64 arrays through both joins;
;; semaphore handles come from create and close only after their waiters exit.
(import stdlib.thread)
(import stdlib.concurrency_registry as registry)
(import stdlib.vector)
(import (thread.handle i64) as thread_i64)
(import (thread.handle bool) as thread_bool)
(import (thread.handle (type unit)) as thread_unit)
(import (vector.vector i64) as i64-vec)
(import stdlib.str_cat)
(import stdlib.string)

(define (test-array-i64-addr [items : (& items (__tl_dyn-array i64))]) : i64
  (unsafe
    (cast
      (ptr->int (ptr-cast (__tl_array-data (deref items)) : (Ptr u8)))
      : i64)))

(define (test-addr->mut-i64 [addr : i64]) : (MutPtr i64)
  (unsafe
    (int->ptr (cast addr : u64) : (MutPtr i64))))

(define (test-read-i64 [addr : i64] [slot : i64]) : i64
  (unsafe
    (ptr-read
      (ptr-cast (ptr-offset (test-addr->mut-i64 addr) slot) : (Ptr i64)))))

(define (test-write-i64! [addr : i64] [slot : i64] [value : i64]) : unit
  (unsafe
    (ptr-write! (ptr-offset (test-addr->mut-i64 addr) slot) value)))

(define (thread-api-worker [ctx : i64]) : i64
  (let
    [out-addr : i64 (test-read-i64 ctx 0)]
    [value : i64 (test-read-i64 ctx 1)]
    [sem-handle : i64 (test-read-i64 ctx 2)]
    (test-write-i64! out-addr 0 value)
    (unsafe
      (thread.semaphore-post (thread.ThreadSemaphore sem-handle)))
    value))

(define (thread-api-join-code [result : thread.ThreadJoinResult]) : i64
  (thread.join-result-value-or result -1))

(define (thread-api-thread-or [spawn : thread.ThreadSpawnResult]) : thread.Thread
  (thread.Thread
    (unsafe
      (thread.spawn-result-handle-or (& spawn) 0))
    (unsafe
      (thread.spawn-result-clear-tid-addr-or (& spawn) 0))
    (unsafe
      (thread.spawn-result-result-addr-or (& spawn) 0))
    ""))

(define (thread-api-join-i64-code [result : thread_i64.JoinResult]) : i64
  (thread_i64.join-value-or result -1))

(define (thread-api-typed-wait-shape [worker : (& worker thread_i64.Handle)]) : thread.ThreadWaitResult
  (thread_i64.wait-for worker 0))

(define (thread-api-wait-ready? [result : thread.ThreadWaitResult]) : bool
  (match result
    [(ThreadWaitReady) true]
    [(ThreadWaitTimedOut) false]
    [(ThreadWaitErr _) false]))

(define (thread-api-wait-timed-out? [result : thread.ThreadWaitResult]) : bool
  (match result
    [(ThreadWaitReady) false]
    [(ThreadWaitTimedOut) true]
    [(ThreadWaitErr _) false]))

(define (thread-api-negative-wait-rejected? [result : thread.ThreadWaitResult]) : bool
  (match result
    [(ThreadWaitReady) false]
    [(ThreadWaitTimedOut) false]
    [(ThreadWaitErr message)
      (string.eq message "thread: wait timeout must be nonnegative")]))

(define (thread-api-i64-vec-build [base : i64]) : i64-vec.Vec
  (let
    [items : i64-vec.Vec (i64-vec.with-capacity 4)]
    (i64-vec.push-ref! (&mut items) base)
    (i64-vec.push-ref! (&mut items) (+ base 10))
    (i64-vec.push-ref! (&mut items) (+ base 20))
    (i64-vec.push-ref! (&mut items) (+ base 30))
    items))

;; Typed task handles carry only a registry token. Each family must spawn,
;; wait and join, and forged, other-kind, stale and copied tokens must fail
;; with the stable invalid-handle error before touching native state.
(define (thread-api-invalid-wait? [result : thread.ThreadWaitResult]) : bool
  (match result
    [(ThreadWaitErr message) (string.eq message "thread: invalid task handle")]
    [_ false]))

(define (thread-api-invalid-message? [message : String]) : bool
  (string.eq message "thread: invalid task handle"))

(define (thread-api-safe-i64-run) : i64
  (let
    [base : i64 40]
    (match (thread_i64.spawn
      (lambda () : i64
        (+ base 2)))
      [(thread_i64.I64SpawnErr _) 30]
      [(thread_i64.I64SpawnOk worker)
        (cond
          [(not (thread-api-wait-ready? (thread_i64.wait-for (& worker) 5000)))
            31]
          [(not (= (thread-api-join-i64-code (thread_i64.join worker)) 42)) 33]
          [else
            ;; Defense-in-depth: raw unsafe task-* calls reject stale/copied tokens.
            (match (unsafe
              (thread.handle-spawn-i64
                (lambda () : i64
                  (+ base 2))))
              [(thread.ThreadTaskSpawnErr _) 30]
              [(thread.ThreadTaskSpawnOk token)
                (cond
                  [(not
                      (thread-api-wait-ready?
                        (unsafe
                          (thread.task-wait-for token thread.task-kind-i64 5000))))
                    31]
                  [(not
                      (thread-api-wait-ready?
                        (unsafe
                          (thread.task-wait-for token thread.task-kind-i64 0))))
                    32]
                  [(match (unsafe
                      (thread.task-join token thread.task-kind-i64))
                      [(thread.ThreadTaskJoinOk value _ _) (not (= value 42))]
                      [(thread.ThreadTaskJoinErr _) true])
                    33]
                  [(not
                      (thread-api-invalid-wait?
                        (unsafe
                          (thread.task-wait-for token thread.task-kind-i64 0))))
                    34]
                  [else
                    (match (unsafe
                      (thread.task-join token thread.task-kind-i64))
                      [(thread.ThreadTaskJoinOk _ _ _) 35]
                      [(thread.ThreadTaskJoinErr message)
                        (if (thread-api-invalid-message? message)
                          42
                          36)])])])])])))

(define (thread-api-safe-bool-unit-run) : i64
  (match (thread_bool.spawn
    (lambda () : bool
      true))
    [(thread_bool.BoolSpawnErr _) 37]
    [(thread_bool.BoolSpawnOk flag)
      (match (thread_unit.spawn
        (lambda () : unit
          unit))
        [(thread_unit.UnitSpawnErr _) 38]
        [(thread_unit.UnitSpawnOk done)
          (cond
            [(not (thread-api-wait-ready? (thread_bool.wait-for (& flag) 5000)))
              40]
            [(not (thread-api-wait-ready? (thread_unit.wait-for (& done) 5000)))
              41]
            [(match (thread_bool.join flag)
                [(thread_bool.BoolJoinOk value) (not value)]
                [(thread_bool.BoolJoinErr _) true])
              44]
            [(match (thread_unit.join done)
                [(thread_unit.UnitJoinOk) false]
                [(thread_unit.UnitJoinErr _) true])
              45]
            [else
              ;; Defense-in-depth: a bool token used as unit fails with invalid-handle.
              (match (unsafe
                (thread.handle-spawn-bool
                  (lambda () : bool
                    true)))
                [(thread.ThreadTaskSpawnErr _) 37]
                [(thread.ThreadTaskSpawnOk token)
                  (cond
                    [(not
                        (thread-api-invalid-wait?
                          (unsafe
                            (thread.task-wait-for token thread.task-kind-unit 0))))
                      39]
                    [(match (unsafe
                        (thread.task-join token thread.task-kind-unit))
                        [(thread.ThreadTaskJoinOk _ _ _) true]
                        [(thread.ThreadTaskJoinErr message)
                          (not (thread-api-invalid-message? message))])
                      43]
                    [(match (unsafe
                        (thread.task-join token thread.task-kind-bool))
                        [(thread.ThreadTaskJoinOk value _ _) (= value 0)]
                        [(thread.ThreadTaskJoinErr _) true])
                      44]
                    [else 42])])])])]))

(define (thread-api-safe-string-run) : i64
  (let
    [base : i64 40]
    (match (thread.spawn-string
      (lambda () : String
        (str_cat.str-cat "thread:" (string.int->string (+ base 2)))))
      [(ThreadStringSpawnErr _) 46]
      [(ThreadStringSpawnOk worker)
        (cond
          [(not
              (thread-api-wait-ready? (thread.wait-for-string (& worker) 5000)))
            49]
          [(match (thread.join-string worker)
              [(ThreadStringJoinOk text) (not (string.eq text "thread:42"))]
              [(ThreadStringJoinErr _) true])
            50]
          [else
            ;; Defense-in-depth: cross-kind wait/join on raw string task token fails.
            (match (unsafe
              (thread.task-spawn
                (lambda ([_ignored : i64]) : i64
                  0)
                thread.task-kind-string
                0
                0))
              [(thread.ThreadTaskSpawnErr _) 46]
              [(thread.ThreadTaskSpawnOk token)
                (cond
                  [(not
                      (thread-api-invalid-wait?
                        (unsafe
                          (thread.task-wait-for
                            token
                            thread.task-kind-i64-vec
                            0))))
                    47]
                  [(match (unsafe
                      (thread.task-join token thread.task-kind-i64-vec))
                      [(thread.ThreadTaskJoinOk _ _ _) true]
                      [(thread.ThreadTaskJoinErr message)
                        (not (thread-api-invalid-message? message))])
                    48]
                  [(match (unsafe
                      (thread.task-join token thread.task-kind-string))
                      [(thread.ThreadTaskJoinOk _ _ _) false]
                      [(thread.ThreadTaskJoinErr _) true])
                    50]
                  [(not
                      (thread-api-invalid-wait?
                        (unsafe
                          (thread.task-wait-for token thread.task-kind-string 0))))
                    51]
                  [else
                    (match (unsafe
                      (thread.task-join token thread.task-kind-string))
                      [(thread.ThreadTaskJoinOk _ _ _) 52]
                      [(thread.ThreadTaskJoinErr message)
                        (if (thread-api-invalid-message? message)
                          42
                          53)])])])])])))

(define (thread-api-safe-i64-vec-run) : i64
  (match (thread.spawn-i64-vec
    (lambda () : i64-vec.Vec
      (thread-api-i64-vec-build 10)))
    [(ThreadI64VecSpawnErr _) 54]
    [(ThreadI64VecSpawnOk worker)
      (cond
        [(not
            (thread-api-wait-ready? (thread.wait-for-i64-vec (& worker) 5000)))
          55]
        [else
          (match (thread.join-i64-vec worker)
            [(ThreadI64VecJoinErr _) 56]
            [(ThreadI64VecJoinOk items)
              (if (and
                (= (i64-vec.len (& items)) 4)
                (= (i64-vec.get (& items) 3 -1) 40))
                42
                57)])])]))

(define (thread-api-safe-box-i64-run) : i64
  ;; Never issued: generation zero, then a generation far in the future.
  (cond
    [(not
        (thread-api-invalid-wait?
          (unsafe
            (thread.task-wait-for 7 thread.task-kind-box-i64 0))))
      58]
    [(not
        (thread-api-invalid-wait?
          (unsafe
            (thread.task-wait-for
              4611686018427387904
              thread.task-kind-box-i64
              0))))
      59]
    [(not
        (thread-api-invalid-wait?
          (unsafe
            (thread.task-wait-for -1024 thread.task-kind-box-i64 0))))
      60]
    [(match (unsafe
        (thread.task-join 7 thread.task-kind-box-i64))
        [(thread.ThreadTaskJoinOk _ _ _) true]
        [(thread.ThreadTaskJoinErr message)
          (not (thread-api-invalid-message? message))])
      61]
    [else
      (match (thread.spawn-box-i64
        (lambda () : (Box i64)
          (box 42)))
        [(ThreadBoxI64SpawnErr _) 62]
        [(ThreadBoxI64SpawnOk worker)
          (cond
            [(not
                (thread-api-wait-ready?
                  (thread.wait-for-box-i64 (& worker) 5000)))
              63]
            [else
              (match (thread.join-box-i64 worker)
                [(ThreadBoxI64JoinOk cell)
                  (if (= (deref cell) 42)
                    42
                    64)]
                [(ThreadBoxI64JoinErr _) 65])])])]))

;; A second task waits on a live token while this thread joins it:
;; exactly the join succeeds, and the racing wait either observes
;; completion under its lease or finds the task already joined.
(define (thread-api-wait-join-race-run) : i64
  (match (unsafe
    (thread.handle-spawn-i64
      (lambda () : i64
        42)))
    [(thread.ThreadTaskSpawnErr _) 66]
    [(thread.ThreadTaskSpawnOk token)
      (match (thread_i64.spawn
        (lambda () : i64
          (let
            [count : i64 0]
            [ok : i64 1]
            (while (< count 200)
              (match (unsafe
                (thread.task-wait-for token thread.task-kind-i64 5000))
                [(ThreadWaitReady) unit]
                [(ThreadWaitTimedOut) (set! ok 0)]
                [(ThreadWaitErr message)
                  (unless
                    (string.eq message "thread: invalid task handle")
                    (set! ok 0))])
              (set! count (+ count 1)))
            ok)))
        [(thread_i64.I64SpawnErr _)
          (match (unsafe
            (thread.task-join token thread.task-kind-i64))
            [(thread.ThreadTaskJoinOk _ _ _) unit]
            [(thread.ThreadTaskJoinErr _) unit])
          67]
        [(thread_i64.I64SpawnOk waiter)
          (let
            [joined : i64
              (match (unsafe
                (thread.task-join token thread.task-kind-i64))
                [(thread.ThreadTaskJoinOk value _ _) value]
                [(thread.ThreadTaskJoinErr _) -1])]
            [waited : i64 (thread-api-join-i64-code (thread_i64.join waiter))]
            (cond [(not (= joined 42)) 68] [(not (= waited 1)) 69] [else 42]))])]))

;; Set by the full-registry task if it ever runs.
(define thread-api-full-task-ran : i64
  0)

;; Waits the starvation waiter has issued on its copy of a joined handle.
(define thread-api-copy-waits : i64
  0)

(define (thread-api-atomic-read [cell : (MutPtr i64)]) : i64
  (unsafe
    (atomic-load cell)))

(define (thread-api-full-task-ran?) : bool
  (=
    (thread-api-atomic-read
      (unsafe
        (ptr-addr-of thread-api-full-task-ran)))
    1))

(define (thread-api-mark-full-task-ran!) : unit
  (unsafe
    (atomic-store! (ptr-addr-of thread-api-full-task-ran) 1)))

(define (thread-api-copy-wait-count) : i64
  (thread-api-atomic-read
    (unsafe
      (ptr-addr-of thread-api-copy-waits))))

(define (thread-api-count-copy-wait!) : unit
  (unsafe
    (atomic-fetch-add! (ptr-addr-of thread-api-copy-waits) 1))
  unit)

;; Reserve every free registry row as an unpublished task row, spawn into the
;; full registry, then free the rows. Spawn must fail before the task runs,
;; reserved rows must not validate as task handles, and spawn works again
;; once rows are free.
(define (thread-api-full-registry-run) : i64
  (let
    [reserved : i64-vec.Vec (i64-vec.with-capacity 16)]
    [full : bool false]
    (while (not full)
      (let
        [token : i64
          (unsafe
            (registry.concurrency-reserve-resource
              registry.concurrency-family-thread
              thread.task-field-count))]
        (if (<= token 0)
          (set! full true)
          (i64-vec.push-ref! (&mut reserved) token))))
    (let
      [spawned : i64
        (match (thread_i64.spawn
          (lambda () : i64
            (thread-api-mark-full-task-ran!)
            1))
          [(thread_i64.I64SpawnOk worker)
            (thread-api-join-i64-code (thread_i64.join worker))
            1]
          [(thread_i64.I64SpawnErr message)
            (if (string.eq message "thread: task registry full")
              0
              2)])]
      [unpublished-token : i64 (i64-vec.get (& reserved) 0 0)]
      [unpublished-wait : bool
        (thread-api-invalid-wait?
          (unsafe
            (thread.task-wait-for unpublished-token thread.task-kind-i64 0)))]
      [unpublished-join : bool
        (match (unsafe
          (thread.task-join unpublished-token thread.task-kind-i64))
          [(thread.ThreadTaskJoinOk _ _ _) false]
          [(thread.ThreadTaskJoinErr message)
            (thread-api-invalid-message? message)])]
      [count : i64 (i64-vec.len (& reserved))]
      [index : i64 0]
      (while (< index count)
        (unsafe
          (registry.concurrency-unreserve-resource
            (i64-vec.get (& reserved) index 0)
            registry.concurrency-family-thread
            thread.task-field-count))
        (set! index (+ index 1)))
      (cond
        [(= count 0) 70]
        [(= spawned 1) 71]
        [(= spawned 2) 72]
        [(thread-api-full-task-ran?) 73]
        [(not unpublished-wait) 74]
        [(not unpublished-join) 75]
        [else
          (match (thread_i64.spawn
            (lambda () : i64
              (thread-api-mark-full-task-ran!)
              42))
            [(thread_i64.I64SpawnErr _) 76]
            [(thread_i64.I64SpawnOk worker)
              (cond
                [(not
                    (= (thread-api-join-i64-code (thread_i64.join worker)) 42))
                  77]
                [(not (thread-api-full-task-ran?)) 78]
                [else 42])])]))))

;; A waiter loops non-blocking waits on a copy of a completed task's handle
;; while this thread joins the original. Once join marks the row closing,
;; every new wait fails, so the join finishes and the waiter sees the
;; invalid-handle error.
(define (thread-api-copy-wait-starvation-run) : i64
  (match (unsafe
    (thread.handle-spawn-i64
      (lambda () : i64
        42)))
    [(thread.ThreadTaskSpawnErr _) 79]
    [(thread.ThreadTaskSpawnOk token)
      (let
        [ready : bool
          (thread-api-wait-ready?
            (unsafe
              (thread.task-wait-for token thread.task-kind-i64 5000)))]
        (match (thread_i64.spawn
          (lambda () : i64
            (let
              [result : i64 -1]
              [spins : i64 0]
              (while (and (< result 0) (< spins 100000000))
                (thread-api-count-copy-wait!)
                (match (unsafe
                  (thread.task-wait-for token thread.task-kind-i64 0))
                  [(ThreadWaitReady) unit]
                  [(ThreadWaitTimedOut) (set! result 0)]
                  [(ThreadWaitErr message)
                    (set!
                      result
                      (if (thread-api-invalid-message? message)
                        1
                        0))])
                (set! spins (+ spins 1)))
              result)))
          [(thread_i64.I64SpawnErr _)
            (match (unsafe
              (thread.task-join token thread.task-kind-i64))
              [(thread.ThreadTaskJoinOk _ _ _) unit]
              [(thread.ThreadTaskJoinErr _) unit])
            80]
          [(thread_i64.I64SpawnOk waiter)
            (let
              [spins : i64 0]
              ;; Join only while the waiter is already looping on the token.
              (while (and
                (< (thread-api-copy-wait-count) 1000)
                (< spins 100000000))
                (set! spins (+ spins 1)))
              (let
                [joined : i64
                  (match (unsafe
                    (thread.task-join token thread.task-kind-i64))
                    [(thread.ThreadTaskJoinOk value _ _) value]
                    [(thread.ThreadTaskJoinErr _) -1])]
                [waited : i64
                  (thread-api-join-i64-code (thread_i64.join waiter))]
                (cond
                  [(not ready) 81]
                  [(not (= joined 42)) 82]
                  [(not (= waited 1)) 83]
                  [else 42])))]))]))

(define (thread-api-safe-wrapper-shapes) : unit
  (let
    [base : i64 40]
    [delta : i64 2]
    [_uncaptured-i64-spawn
      (thread_i64.spawn
        (lambda () : i64
          17))]
    [_captured-i64-spawn
      (thread_i64.spawn
        (lambda () : i64
          (+ base delta)))]
    [_string-spawn
      (thread.spawn-string
        (lambda () : String
          (str_cat.str-cat "thread:" (string.int->string (+ base 2)))))]
    [_vector-spawn
      (thread.spawn-i64-vec
        (lambda () : i64-vec.Vec
          (thread-api-i64-vec-build 10)))]
    [_box-spawn
      (thread.spawn-box-i64
        (lambda () : (Box i64)
          (box 42)))]
    unit))

(define (thread-api-negative-semaphore-rejected?) : bool
  (=
    (unsafe
      (thread.semaphore-create-handle-or -1 -1))
    -1))

(define (thread-api-large-semaphore-rejected?) : bool
  (=
    (unsafe
      (thread.semaphore-create-handle-or 2147483648 -1))
    -1))

(define (thread-api-bounded-wait-worker [sem-handle : i64]) : i64
  (if (unsafe
    (thread.semaphore-wait (thread.ThreadSemaphore sem-handle)))
    42
    -1))

(define (thread-api-bounded-wait-run [sem : thread.ThreadSemaphore]) : i64
  (match (unsafe
    (thread.spawn thread-api-bounded-wait-worker sem.handle))
    [(ThreadSpawnErr _) 14]
    [(ThreadSpawnOk worker)
      (let
        [result : i64 42]
        [released : bool false]
        [join-code : i64 -1]
        (if (not
          (thread-api-negative-wait-rejected?
            (unsafe
              (thread.wait-for (& worker) -1))))
          (set! result 15)
          unit)
        (if (and
          (= result 42)
          (not
            (thread-api-wait-timed-out?
              (unsafe
                (thread.wait-for (& worker) 0)))))
          (set! result 16)
          unit)
        (if (and
          (= result 42)
          (not
            (thread-api-wait-timed-out?
              (unsafe
                (thread.wait-for (& worker) 1)))))
          (set! result 17)
          unit)
        (if (and
          (= result 42)
          (not
            (thread-api-wait-timed-out?
              (unsafe
                (thread.wait-for (& worker) 0)))))
          (set! result 18)
          unit)
        (set!
          released
          (unsafe
            (thread.semaphore-post sem)))
        (if (not released)
          (set! result 19)
          (begin
            (if (and
              (= result 42)
              (not
                (thread-api-wait-ready?
                  (unsafe
                    (thread.wait-for (& worker) 5000)))))
              (set! result 20)
              unit)
            (if (and
              (= result 42)
              (not
                (thread-api-wait-ready?
                  (unsafe
                    (thread.wait-for (& worker) 0)))))
              (set! result 21)
              unit)
            (set!
              join-code
              (thread-api-join-code
                (unsafe
                  (thread.join worker))))
            (if (and (= result 42) (not (= join-code 42)))
              (set! result 22)
              unit)
            (if (and
              (= result 42)
              (not
                (unsafe
                  (thread.semaphore-close sem))))
              (set! result 23)
              unit)))
        result)]))

(define (thread-api-finish-run
  [sem : thread.ThreadSemaphore]
  [a : thread.Thread]
  [b : thread.Thread]
  [out-a : (__tl_dyn-array i64)]
  [out-b : (__tl_dyn-array i64)]) : i64
  (let
    [result : i64 42]
    [a-code : i64 -1]
    [b-code : i64 -1]
    (if (not
      (unsafe
        (thread.semaphore-wait sem)))
      (set! result 4)
      unit)
    (if (and
      (= result 42)
      (not
        (unsafe
          (thread.semaphore-wait sem))))
      (set! result 5)
      unit)
    (set!
      a-code
      (thread-api-join-code
        (unsafe
          (thread.join a))))
    (set!
      b-code
      (thread-api-join-code
        (unsafe
          (thread.join b))))
    (if (and
      (= result 42)
      (not
        (unsafe
          (thread.semaphore-close sem))))
      (set! result 6)
      unit)
    (if (and (= result 42) (not (= (array-ref out-a 0) 11)))
      (set! result 7)
      unit)
    (if (and (= result 42) (not (= (array-ref out-b 0) 31)))
      (set! result 8)
      unit)
    (if (and (= result 42) (not (= a-code 11)))
      (set! result 9)
      unit)
    (if (and (= result 42) (not (= b-code 31)))
      (set! result 10)
      unit)
    result))

(define (thread-api-run-with-semaphore [sem : thread.ThreadSemaphore]) : i64
  (let
    [out-a : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [out-b : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [ctx-a : (__tl_dyn-array i64) (__tl_make-array i64 3)]
    [ctx-b : (__tl_dyn-array i64) (__tl_make-array i64 3)]
    [sem-handle : i64 sem.handle]
    (set! (array-ref ctx-a 0) (test-array-i64-addr (& out-a)))
    (set! (array-ref ctx-a 1) 11)
    (set! (array-ref ctx-a 2) sem-handle)
    (set! (array-ref ctx-b 0) (test-array-i64-addr (& out-b)))
    (set! (array-ref ctx-b 1) 31)
    (set! (array-ref ctx-b 2) sem-handle)
    (let
      [a-spawn : thread.ThreadSpawnResult
        (unsafe
          (thread.spawn thread-api-worker (test-array-i64-addr (& ctx-a))))]
      (if (not (thread.spawn-result-ok? (& a-spawn)))
        2
        (let
          [a : thread.Thread (thread-api-thread-or a-spawn)]
          [b-spawn : thread.ThreadSpawnResult
            (unsafe
              (thread.spawn thread-api-worker (test-array-i64-addr (& ctx-b))))]
          (if (not (thread.spawn-result-ok? (& b-spawn)))
            3
            (thread-api-finish-run
              sem
              a
              (thread-api-thread-or b-spawn)
              out-a
              out-b)))))))

(define (main) : i64
  (let
    [safe-code : i64 (thread-api-safe-i64-run)]
    [safe-bool-unit-code : i64 (thread-api-safe-bool-unit-run)]
    [race-code : i64 (thread-api-wait-join-race-run)]
    [full-code : i64 (thread-api-full-registry-run)]
    [starve-code : i64 (thread-api-copy-wait-starvation-run)]
    [safe-string-code : i64 (thread-api-safe-string-run)]
    [safe-vec-code : i64 (thread-api-safe-i64-vec-run)]
    [safe-box-code : i64 (thread-api-safe-box-i64-run)]
    (cond
      [(< (thread.default-worker-count) 1) 1]
      [(not (= safe-code 42)) safe-code]
      [(not (= safe-bool-unit-code 42)) safe-bool-unit-code]
      [(not (= race-code 42)) race-code]
      [(not (= full-code 42)) full-code]
      [(not (= starve-code 42)) starve-code]
      [(not (= safe-string-code 42)) safe-string-code]
      [(not (= safe-vec-code 42)) safe-vec-code]
      [(not (= safe-box-code 42)) safe-box-code]
      [(not (thread-api-negative-semaphore-rejected?)) 11]
      [(not (thread-api-large-semaphore-rejected?)) 12]
      [else
        (let
          [wait-sem-handle : i64
            (unsafe
              (thread.semaphore-create-handle-or 0 -1))]
          (if (= wait-sem-handle -1)
            13
            (let
              [wait-code : i64
                (thread-api-bounded-wait-run
                  (thread.ThreadSemaphore wait-sem-handle))]
              (if (not (= wait-code 42))
                wait-code
                (let
                  [sem-handle : i64
                    (unsafe
                      (thread.semaphore-create-handle-or 0 -1))]
                  (if (= sem-handle -1)
                    24
                    (thread-api-run-with-semaphore
                      (thread.ThreadSemaphore sem-handle))))))))])))