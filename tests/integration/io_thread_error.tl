(import stdlib.io)
(import stdlib.thread)
(import (thread.handle i64) as task)

(define ready : i64
  0)
(define released : i64
  0)

(cfg
  windows
  (extern (set-native-error [code : i32]) : unit (:symbol "SetLastError")))
(cfg windows (extern (native-error) : i32 (:symbol "GetLastError")))

(define (check-get [expected : i64]) : bool
  (cfg windows (set-native-error (cast 1234 : i32)))
  (let
    [value : i64 (io.last-error-code)]
    (and
      (= value expected)
      (cfg windows (= (native-error) (cast 1234 : i32)) true))))

(define (check-set [code : i64]) : bool
  (cfg windows (set-native-error (cast 5678 : i32)))
  (io.set-error-code code)
  (cfg windows (= (native-error) (cast 5678 : i32)) true))

(define (worker [code : i64]) : i64
  (let
    [fresh : bool (check-get 0)]
    [written : bool (with-arena outer (with-arena inner (check-set code)))]
    (unsafe
      (atomic-fetch-add! (ptr-addr-of ready) 1))
    (while (=
      (unsafe
        (atomic-load (ptr-addr-of released)))
      0)
      unit)
    (if (and fresh written (check-get code))
      42
      1)))

(define (joined? [h : task.Handle]) : bool
  (match (task.join h)
    [(task.I64JoinOk value) (= value 42)]
    [(task.I64JoinErr _) false]))

(define (release!) : unit
  (unsafe
    (atomic-store! (ptr-addr-of released) 1)))

(define (wait-ready [n : i64]) : unit
  (while (<
    (unsafe
      (atomic-load (ptr-addr-of ready)))
    n)
    unit))

(define (two-live?) : bool
  (match (task.spawn
    (lambda () : i64
      (worker 13)))
    [(task.I64SpawnErr _) false]
    [(task.I64SpawnOk first)
      (wait-ready 1)
      (match (task.spawn
        (lambda () : i64
          (worker 22)))
        [(task.I64SpawnErr _)
          (release!)
          (joined? first)
          false]
        [(task.I64SpawnOk second)
          (wait-ready 2)
          (let
            [parent : bool (check-get 2)]
            (release!)
            (let
              [a : bool (joined? first)]
              [b : bool (joined? second)]
              (and parent a b)))])]))

(define (main) : i64
  (if (and
    (check-get 0)
    (check-set -9223372036854775808)
    (check-get -9223372036854775808)
    (check-set 0)
    (check-get 0)
    (check-set 2)
    (two-live?))
    (let
      [i : i64 0]
      (while (< i 32)
        (match (task.spawn
          (lambda () : i64
            (worker 5)))
          [(task.I64SpawnErr _) (return 3)]
          [(task.I64SpawnOk h) (when (not (joined? h)) (return 4))])
        (set! i (+ i 1)))
      (if (check-get 2)
        42
        5))
    1))