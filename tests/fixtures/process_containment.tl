(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(cfg windows (import stdlib.iterator))
(import stdlib.process)
(import stdlib.process_harness as harness)
(import stdlib.process_runtime as runtime)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.test)
(import stdlib.time)
(cfg
  process-linux-test-hooks
  (import tests.integration.process_runtime_linux_hooks as hooks))

(cfg
  windows
  (unsafe
    (extern (get-pid) : i32 (:symbol "GetCurrentProcessId"))))

(cfg
  windows
  (unsafe
    (extern (get-std-handle [stream : i32]) : i64 (:symbol "GetStdHandle"))))

(cfg
  windows
  (unsafe
    (extern (close-handle [handle : i64]) : i32 (:symbol "CloseHandle"))))

(cfg
  windows
  (unsafe
    (extern (open-process [rights : i32] [inherit : i32] [pid : i32]) : i64 (:symbol "OpenProcess"))))

(cfg
  windows
  (unsafe
    (extern (wait-single [handle : i64] [milliseconds : i32]) : i32 (:symbol "WaitForSingleObject"))))

(cfg
  windows
  (unsafe
    (extern (get-current-process) : i64 (:symbol "GetCurrentProcess"))))

(cfg
  windows
  (unsafe
    (extern (get-handle-count [process : i64] [count : (MutPtr i32)]) : i32 (:symbol "GetProcessHandleCount"))))

(cfg
  (not (any process-linux-test-hooks process-windows-test-hooks))
  (import stdlib.thread))
(cfg
  (not (any process-linux-test-hooks process-windows-test-hooks))
  (import (thread.handle i64) as launch_thread))

(define (marker [name : (& str)] [kind : (& str)]) : String
  (str_cat.str-cat name "." kind))

(define (write-marker [path : String] [contents : String]) : unit
  (let
    [pending : String (marker path "pending")]
    (io.write-file (& pending) (byte_buf.str-as-bytes (& contents)))
    (test.assert-i64-eq
      (fs.rename-status (& pending) (& path))
      0
      "publish marker")))

(define (read-marker [path : String]) : String
  (let
    [attempt : i64 0]
    (while (< attempt 2000)
      (when
        (io.file-exists? (string.copy path))
        (let
          [contents : String
            (byte_buf.to-string (io.read-file (string.copy path)))]
          (when (> (string.string-length contents) 0) (return contents))))
      (let
        [_slept : time.ResultTimeUnit (time.sleep-ms 5)]
        unit)
      (set! attempt (+ attempt 1)))
    (io.panic (str_cat.str-cat "missing or empty marker " path))))

(define (publish-pid [name : (& str)] [kind : (& str)]) : unit
  (let
    [pid : i64
      (unsafe
        (cfg windows (cast (get-pid) : i64) (syscall 39)))]
    (write-marker (marker name kind) (string.int->string pid))))

(define (handle-count) : i64
  (cfg
    windows
    (unsafe
      (let
        [count : i32 0]
        (test.assert-true
          (!= (get-handle-count (get-current-process) (ptr-addr-of count)) 0)
          "Win32 handle count")
        (cast count : i64)))
    (string.string-length (fs.read-dir "/proc/self/fd"))))

(define (target-handle [name : (& str)] [kind : (& str)]) : i64
  (let
    [pid : i64 (string.>int (read-marker (marker name kind)))]
    (test.assert-true (> pid 0) "positive PID")
    (cfg
      windows
      (unsafe
        (let
          [handle : i64 (open-process 0x100000 0 (cast pid : i32))]
          (test.assert-true (!= handle 0) "open descendant handle")
          handle))
      pid)))

(define (assert-running [handle : i64]) : unit
  (unsafe
    (cfg
      windows
      (test.assert-i64-eq
        (cast (wait-single handle 0) : i64)
        258
        "other launch remains live")
      (test.assert-i64-eq (syscall 62 handle 0) 0 "other launch remains live"))))

(define (assert-drained [handle : i64]) : unit
  (unsafe
    (cfg
      windows
      (begin
        (test.assert-i64-eq
          (cast (wait-single handle 0) : i64)
          0
          "descendant exited before release")
        (test.assert-true
          (!= (close-handle handle) 0)
          "close descendant test handle"))
      (test.assert-i64-eq
        (syscall 62 handle 0)
        -3
        "descendant exited and reaped before release"))))

(cfg
  windows
  (unsafe
    (define (native-launch [name : (& str)] [mode : (& str)]) : unit
      (unsafe
        (let
          [public-command : process.ProcessCommand
            (process.command
              (io.arg 0)
              (process.args-cons
                (string.copy mode)
                (process.args-single (string.copy name))))]
          [command : runtime.ProcessRuntimeCommand
            (process.runtime-command public-command)]
          [path : (__tl_dyn-array u8)
            (io.c-string (runtime.command-executable command))]
          [line : (__tl_dyn-array u8)
            (io.c-string (runtime.windows-cmdline command))]
          [startup : (Array u64 13) (make-array u64 13)]
          [info : (Array u64 3) (make-array u64 3)]
          (set! (array-ref startup 0) (cast 104 : u64))
          (set! (array-ref startup 7) (shl (cast 0x100 : u64) 32))
          (set! (array-ref startup 10) (cast (get-std-handle -10) : u64))
          (set! (array-ref startup 11) (cast (get-std-handle -11) : u64))
          (set! (array-ref startup 12) (cast (get-std-handle -12) : u64))
          (test.assert-true
            (!=
              (runtime.win-create-process
                (cast (ptr->int (io.array-const-ptr path)) : i64)
                (cast (ptr->int (io.array-const-ptr line)) : i64)
                0
                0
                1
                0
                0
                0
                (cast (ptr->int (__tl_array-data startup)) : i64)
                (cast (ptr->int (__tl_array-data info)) : i64))
              0)
            "start descendant")
          (when
            (string.eq mode "race-writer")
            (test.assert-i64-eq
              (cast (wait-single (cast (array-ref info 0) : i64) 5000) : i64)
              0
              "racing writer exited"))
          (test.assert-true
            (!= (close-handle (cast (array-ref info 1) : i64)) 0)
            "close descendant thread")
          (test.assert-true
            (!= (close-handle (cast (array-ref info 0) : i64)) 0)
            "close descendant process"))))))

(define (run-worker [name : (& str)] [mode : (& str)]) : i64
  (io.write-print-piece 1 false mode)
  (io.print-error mode)
  (cfg
    (not windows)
    (unsafe
      (when
        (and (string.eq name "late-drain") (string.eq mode "grandchild"))
        ;; This adopted child exits on our release marker, so the supervisor
        ;; cannot see ECHILD before the caller has exercised its retry.
        (test.assert-i64-eq (syscall 109 0 0) 0 "isolate the late descendant"))))
  (publish-pid name mode)
  (when
    (string.eq mode "worker")
    (unsafe
      (cfg
        windows
        (native-launch name "grandchild")
        (let
          [pid : i64 (syscall 57)]
          (test.assert-true (>= pid 0) "fork grandchild")
          (when (= pid 0) (io.platform-exit (run-worker name "grandchild")))))))
  (when
    (string.eq mode "worker")
    (let
      [_ready : String (read-marker (marker name "grandchild"))]
      unit))
  (cfg
    windows
    (unsafe
      (when
        (and
          (string.eq mode "worker")
          (or (string.eq name "race-natural") (string.eq name "race-forced")))
        (while true
          (native-launch name "race-writer")))))
  (let
    [attempt : i64 0]
    [release : String
      (marker
        name
        (if (or
          (string.eq name "late-drain")
          (string.eq name "partial")
          (string.eq name "drop-exited-leader"))
          "release-late"
          "release"))]
    (while (< attempt 15000)
      (when
        (and
          (or (string.eq mode "grandchild") (string.eq name "partial"))
          (io.file-exists? (string.copy release)))
        (cfg
          process-linux-test-hooks
          (when
            (string.eq name "partial")
            (let
              [_slept : time.ResultTimeUnit (time.sleep-ms 100)]
              unit)
            (write-marker
              (marker name (str_cat.str-cat (string.copy mode) "-done"))
              "exited")))
        (return 24))
      (io.print "x")
      (io.print-error "y")
      (let
        [_slept : time.ResultTimeUnit (time.sleep-ms 1)]
        unit)
      (set! attempt (+ attempt 1))))
  99)

(define (run-leader [name : (& str)]) : i64
  (unsafe
    (cfg
      windows
      (native-launch name "worker")
      (let
        [pid : i64 (syscall 57)]
        (test.assert-true (>= pid 0) "fork worker")
        (when (= pid 0) (io.platform-exit (run-worker name "worker"))))))
  (cfg
    windows
    (unsafe
      (when
        (string.eq name "held-writer")
        (write-marker
          (marker name "handle")
          (string.int->string (get-std-handle -11))))))
  (publish-pid name "leader")
  (read-marker (marker name "release"))
  23)

(cfg
  windows
  (define (run-seal-leader [name : (& str)]) : i64
    (unsafe
      (native-launch name "worker"))
    (publish-pid name "leader")
    (read-marker (marker name "spawn-next"))
    (unsafe
      (native-launch name "after-seal"))
    (read-marker (marker name "after-seal"))
    (write-marker (marker name "spawned") "ok")
    (read-marker (marker name "release"))
    23))

(define (leader-command [name : (& str)]) : process.ProcessCommand
  (let
    [command : process.ProcessCommand
      (process.command
        (io.arg 0)
        (process.args-cons "leader" (process.args-single (string.copy name))))]
    (if (or (string.eq name "forced") (string.eq name "bounded-forced"))
      ;; More than a pipe's capacity. Neither the leader nor its descendants
      ;; read stdin, so start must publish the owner independently of input.
      (process.command-with-stdin
        command
        (byte_buf.to-string (byte_buf.from-array (__tl_make-array u8 262144))))
      command)))

(define (launch [name : (& str)]) : process.ResultProcessChild
  (process.start-contained (leader-command name)))

(define (launch-capture [name : (& str)] [stdout-cap : i64] [stderr-cap : i64]) : process.ResultProcessChild
  (launch-capture-with-channel name stdout-cap stderr-cap false))

(define (launch-capture-with-channel
  [name : (& str)]
  [stdout-cap : i64]
  [stderr-cap : i64]
  [private? : bool]) : process.ResultProcessChild
  (match (process.capture-limits
    stdout-cap
    stderr-cap
    (process.FailAndTerminate))
    [(process.OkProcessCaptureLimits limits)
      (if private?
        (with
          ([channel
              (harness.open-parent-channel 0 0 0 false)
              harness.cleanup-parent-channel])
          (unsafe
            (process.start-test-harness
              (leader-command name)
              (&mut channel)
              (& limits))))
        (process.start-bounded (leader-command name) (& limits)))]
    [_ (io.panic "valid tree capture limits")]))

(define (clear-markers [name : (& str)]) : unit
  (fs.remove-file-status (marker name "leader"))
  (fs.remove-file-status (marker name "worker"))
  (fs.remove-file-status (marker name "grandchild"))
  (fs.remove-file-status (marker name "release"))
  unit)

(define (assert-output [output : process.ProcessOutput] [status : i64]) : unit
  (test.assert-i64-eq
    (process.output-status output)
    status
    "direct child exit status")
  (test.assert-true
    (string.contains (process.output-stdout output) "worker")
    "capture descendant stdout")
  (test.assert-true
    (string.contains (process.output-stdout output) "grandchild")
    "capture grandchild stdout")
  (test.assert-true
    (string.contains (process.output-stderr output) "worker")
    "capture descendant stderr")
  (test.assert-true
    (string.contains (process.output-stderr output) "grandchild")
    "capture grandchild stderr"))

(define (run-drop [name : (& str)] [other : (&mut process.ProcessChild)]) : unit
  (match (launch name)
    [(process.OkProcessChild child)
      (let
        [leader : i64 (target-handle name "leader")]
        [worker : i64 (target-handle name "worker")]
        [grandchild : i64 (target-handle name "grandchild")]
        (with
          ([_owner child process.cleanup-process-child])
          (write-marker (marker "natural" "release") "go")
          (match (process.wait other)
            [(process.OkProcessOutput output) (assert-output output 23)]
            [(process.ErrProcessOutput error)
              (io.panic (process.error-message error))])
          (assert-running leader)
          (assert-running worker)
          (assert-running grandchild)
          unit)
        (assert-drained leader)
        (assert-drained worker)
        (assert-drained grandchild))]
    [(process.ErrProcessChild error) (io.panic (process.error-message error))]))

(define (run-concurrent) : unit
  (let
    [before : i64 (handle-count)]
    (match (launch "natural")
      [(process.OkProcessChild child)
        (with
          ([owner child process.cleanup-process-child])
          (let
            [leader : i64 (target-handle "natural" "leader")]
            [worker : i64 (target-handle "natural" "worker")]
            [grandchild : i64 (target-handle "natural" "grandchild")]
            (run-drop "forced" (&mut owner))
            (assert-drained leader)
            (assert-drained worker)
            (assert-drained grandchild)))]
      [(process.ErrProcessChild error) (io.panic (process.error-message error))])
    (test.assert-i64-eq (handle-count) before "no leaked handle or descriptor")
    (clear-markers "natural")
    (clear-markers "forced")))

(define (assert-consumed [owner : (&mut process.ProcessChild)]) : unit
  (match (process.wait-for owner 0)
    [(process.ProcessWaitErr (process.ProcessWaitFailed detail))
      (test.assert-true
        (string.contains detail "invalid or consumed")
        "operation consumed original owner")]
    [_ (io.panic "expected consumed child")]))

(define (run-bounded [name : (& str)] [force? : bool] [duration : i64]) : unit
  (let
    [before : i64 (handle-count)]
    (match (launch name)
      [(process.OkProcessChild child)
        (with
          ([owner child process.cleanup-process-child])
          (let
            [leader : i64 (target-handle name "leader")]
            [worker : i64 (target-handle name "worker")]
            [grandchild : i64 (target-handle name "grandchild")]
            (cfg
              windows
              (when
                (or
                  (string.eq name "race-natural")
                  (string.eq name "race-forced"))
                (let
                  [_ready : String (read-marker (marker name "racing"))]
                  unit)))
            (match (process.wait-for (&mut owner) duration)
              [(process.ProcessWaitTimeout moved)
                (with
                  ([live moved process.cleanup-process-child])
                  (assert-consumed (&mut owner))
                  (assert-running leader)
                  (assert-running worker)
                  (assert-running grandchild)
                  (if force?
                    (match (process.terminate-and-wait (&mut live))
                      [(process.OkProcessOutput output)
                        (assert-output output (cfg windows 1 137))]
                      [(process.ErrProcessOutput error)
                        (io.panic (process.error-message error))])
                    (begin
                      (write-marker (marker name "release") "go")
                      (match (process.wait-for (&mut live) 5000)
                        [(process.ProcessWaitReady output)
                          (assert-output output 23)]
                        [(process.ProcessWaitErr error)
                          (io.panic (process.error-message error))]
                        [_ (io.panic "contained tree did not settle")])))
                  (assert-consumed (&mut live)))]
              [(process.ProcessWaitErr error)
                (io.panic (process.error-message error))]
              [_ (io.panic "live contained tree should time out")])
            (assert-drained leader)
            (assert-drained worker)
            (assert-drained grandchild)))]
      [(process.ErrProcessChild error) (io.panic (process.error-message error))])
    (test.assert-i64-eq
      (handle-count)
      before
      "bounded settlement releases resources")
    (clear-markers name)))

(cfg
  (any process-linux-test-hooks process-windows-test-hooks)
  (define (run-recoverable-faults) : unit
    (let
      [before : i64 (handle-count)]
      (cfg
        process-linux-test-hooks
        (begin
          (hooks.reset!)
          (hooks.fail-on! runtime.process-linux-syscall-kill 1 5)))
      (match (launch "retry")
        [(process.OkProcessChild child)
          (with
            ([owner child process.cleanup-process-child])
            (let
              [leader : i64 (target-handle "retry" "leader")]
              [worker : i64 (target-handle "retry" "worker")]
              [grandchild : i64 (target-handle "retry" "grandchild")]
              (cfg
                windows
                (runtime.windows-test-arm 17 1 0)
                (begin
                  (hooks.reset!)
                  (hooks.fail-on! runtime.process-linux-syscall-observe 1 5)))
              (match (process.wait-for (&mut owner) 0)
                [(process.ProcessWaitErr (process.ProcessWaitFailed detail))
                  (test.assert-true
                    (string.contains
                      detail
                      (cfg windows "WaitForSingleObject" "wait failed"))
                    "bounded observation preserves native failure")]
                [_ (io.panic "expected observation error")])
              (cfg
                windows
                (runtime.windows-test-arm 17 1 0)
                (begin
                  (hooks.reset!)
                  (hooks.fail-on! runtime.process-linux-syscall-wait-before 1 5)))
              (match (process.wait (&mut owner))
                [(process.ErrProcessOutput (process.ProcessWaitFailed detail))
                  (test.assert-true
                    (string.contains
                      detail
                      (cfg windows "WaitForSingleObject" "wait failed"))
                    "blocking wait preserves native failure")]
                [_ (io.panic "expected pre-reap wait error")])
              (cfg windows (runtime.windows-test-arm 44 1 0))
              (match (process.terminate-and-wait (&mut owner))
                [(process.ErrProcessOutput (process.ProcessWaitFailed detail))
                  (test.assert-true
                    (string.contains
                      detail
                      (cfg windows "TerminateJobObject" "terminate failed (-5)"))
                    "force request preserves native failure")]
                [_ (io.panic "expected termination request error")])
              (assert-running leader)
              (assert-running worker)
              (assert-running grandchild)
              (cfg
                windows
                (runtime.windows-test-arm 17 1 0)
                (begin
                  (hooks.reset!)
                  (hooks.fail-on! runtime.process-linux-syscall-wait-before 1 5)))
              (match (process.terminate-and-wait (&mut owner))
                [(process.ErrProcessOutput (process.ProcessWaitFailed detail))
                  (test.assert-true
                    (string.contains
                      detail
                      (cfg windows "WaitForSingleObject" "wait failed"))
                    "accepted force request preserves recoverable wait failure")]
                [_
                  (io.panic
                    "expected recoverable wait error after termination request")])
              (match (process.terminate-and-wait (&mut owner))
                [(process.OkProcessOutput output)
                  (assert-output output (cfg windows 1 137))]
                [(process.ErrProcessOutput error)
                  (io.panic (process.error-message error))])
              (assert-consumed (&mut owner))
              (assert-drained leader)
              (assert-drained worker)
              (assert-drained grandchild)))]
        [(process.ErrProcessChild error)
          (io.panic (process.error-message error))])
      (test.assert-i64-eq (handle-count) before "retry releases all resources")
      (clear-markers "retry"))))

(cfg
  (any process-windows-test-hooks process-linux-test-hooks)
  (define (run-partial-drain [drop? : bool]) : unit
    (let
      [before : i64 (handle-count)]
      (cfg
        process-linux-test-hooks
        (begin
          (hooks.reset!)
          (hooks.fail-on! runtime.process-linux-syscall-kill 1 1)
          (when
            drop?
            (hooks.fail-second-on! runtime.process-linux-syscall-kill 2 1))))
      (match (launch "partial")
        [(process.OkProcessChild child)
          (let
            [leader : i64 (target-handle "partial" "leader")]
            [worker : i64 (target-handle "partial" "worker")]
            [grandchild : i64 (target-handle "partial" "grandchild")]
            (with
              ([owner child process.cleanup-process-child])
              (cfg windows (runtime.windows-test-arm 48 2 0))
              (write-marker (marker "partial" "release") "go")
              (match (process.wait (&mut owner))
                [(process.ErrProcessOutput (process.ProcessWaitFailed detail))
                  (test.assert-true
                    (string.contains
                      detail
                      (cfg
                        windows
                        "WaitForSingleObject(job member) failed (258)"
                        "terminate failed (-1)"))
                    "partial drain preserves native error")]
                [_ (io.panic "expected partial drain failure")])
              (cfg
                windows
                (runtime.windows-test-arm 48 1 0)
                (when
                  drop?
                  (write-marker (marker "partial" "release-late") "go")))
              (unless
                drop?
                (cfg
                  windows
                  (match (process.terminate-and-wait (&mut owner))
                    [(process.ErrProcessOutput
                        (process.ProcessWaitFailed detail))
                      (test.assert-true
                        (string.contains
                          detail
                          "WaitForSingleObject(job member) failed (258)")
                        "retry waits on outstanding pin")]
                    [_ (io.panic "expected retained job member")]))
                (match (process.terminate-and-wait (&mut owner))
                  [(process.OkProcessOutput output) (assert-output output 23)]
                  [(process.ErrProcessOutput error)
                    (io.panic (process.error-message error))])
                (assert-consumed (&mut owner))))
            (assert-drained leader)
            (assert-drained worker)
            (assert-drained grandchild))]
        [(process.ErrProcessChild error)
          (io.panic (process.error-message error))])
      (cfg
        windows
        (test.assert-i64-eq
          runtime.windows-test-operation
          0
          "cleanup waited for retained member"))
      (test.assert-i64-eq
        (handle-count)
        before
        "partial drain releases resources")
      (cfg
        process-linux-test-hooks
        (begin
          (when
            drop?
            ;; Both signals were denied. Drop must block through natural exit
            ;; and ECHILD without sending a third signal.
            (test.assert-i64-eq
              (fs.remove-file-status (marker "partial" "worker-done"))
              0
              "worker exited naturally")
            (test.assert-i64-eq
              (fs.remove-file-status (marker "partial" "grandchild-done"))
              0
              "grandchild exited naturally")
            (test.assert-i64-eq
              (fs.remove-file-status (marker "partial" "release-late"))
              0
              "remove late release"))
          (hooks.reset!)))
      (clear-markers "partial"))))

(cfg
  process-windows-test-hooks
  (define (assert-capture-drain-timeout
    [result : process.ProcessCaptureWaitResult]) : unit
    (match result
      [(process.ProcessCaptureWaitErr
          (process.ProcessCaptureProcessFailed
            (process.ProcessWaitFailed detail)))
        (test.assert-true
          (string.contains
            detail
            "WaitForSingleObject(job member) failed (258)")
          "bounded wait reports the outstanding member")]
      [(process.ProcessCaptureTimeout child)
        (process.cleanup-process-child child)
        (io.panic "expected recoverable bounded Job drain timeout")]
      [_ (io.panic "expected recoverable bounded Job drain timeout")])))

(cfg
  process-windows-test-hooks
  (define (run-bounded-partial-drain
    [limit? : bool]
    [drop? : bool]
    [private? : bool]) : unit
    (let
      [before : i64 (handle-count)]
      (match (launch-capture-with-channel
        "partial"
        (if limit?
          0
          16384)
        16384
        private?)
        [(process.OkProcessChild child)
          (let
            [leader : i64 (target-handle "partial" "leader")]
            [worker : i64 (target-handle "partial" "worker")]
            [grandchild : i64 (target-handle "partial" "grandchild")]
            (with
              ([owner child process.cleanup-process-child])
              (runtime.windows-test-arm 48 2 0)
              (assert-capture-drain-timeout
                (if limit?
                  (process.wait-for-capture (&mut owner) 0)
                  (process.terminate-and-wait-capture (&mut owner))))
              (runtime.windows-test-arm 48 1 0)
              (unless
                drop?
                (assert-capture-drain-timeout
                  (process.wait-for-capture (&mut owner) 0))
                (let
                  [output : process.ProcessCapturedOutput
                    (match (process.wait-for-capture (&mut owner) 0)
                      [(process.ProcessCaptureOutputLimit output)
                        (test.assert-true
                          limit?
                          "preserve initial output limit")
                        (test.assert-i64-eq
                          output.stdout.retained
                          0
                          "zero stdout cap")
                        (test.assert-true
                          output.stdout.exceeded
                          "stdout exceeded its cap")
                        output]
                      [(process.ProcessCaptureReady output)
                        (test.assert-true
                          (not limit?)
                          "explicit termination preserves capture reason")
                        (test.assert-i64-eq
                          output.stdout.retained
                          output.stdout.observed
                          "retry retains complete stdout")
                        (test.assert-true
                          (string.contains
                            (byte_buf.bytes-to-string
                              (byte_buf.as-bytes (& output.stdout.bytes)))
                            "grandchild")
                          "retry retains grandchild stdout")
                        output]
                      [_ (io.panic "expected capture after retained Job drain")])]
                  (test.assert-i64-eq
                    output.status
                    1
                    "termination status survives drain")
                  (test.assert-i64-eq
                    output.stderr.retained
                    output.stderr.observed
                    "retry retains complete stderr")
                  (test.assert-true
                    (string.contains
                      (byte_buf.bytes-to-string
                        (byte_buf.as-bytes (& output.stderr.bytes)))
                      "grandchild")
                    "retry retains grandchild stderr"))
                (assert-consumed (&mut owner))))
            (assert-drained leader)
            (assert-drained worker)
            (assert-drained grandchild))]
        [(process.ErrProcessChild error)
          (io.panic (process.error-message error))])
      (test.assert-i64-eq
        runtime.windows-test-operation
        0
        "drop waits on retained member")
      (test.assert-i64-eq
        (handle-count)
        before
        "bounded partial drain releases resources")
      (clear-markers "partial"))))

(cfg
  (not windows)
  (unsafe
    (define (run-ignored-sigchld) : unit
      (unsafe
        (let
          [ignored : (Array i64 4) (array 1 0 0 0)]
          [previous : (Array i64 4) (make-array i64 4)]
          [ignore-address : i64
            (cast (ptr->int (__tl_array-data ignored)) : i64)]
          [old-address : i64 (cast (ptr->int (__tl_array-data previous)) : i64)]
          (test.assert-i64-eq
            (syscall 13 17 ignore-address old-address 8)
            0
            "ignore launcher SIGCHLD")
          (match (process.start-contained
            (process.command (io.arg 0) (process.args-single "check-sigchld")))
            [(process.OkProcessChild child)
              (with
                ([owner child process.cleanup-process-child])
                (test.assert-i64-eq
                  (process.result-status-or (process.wait (&mut owner)) -1)
                  27
                  "exec preserves inherited SIG_IGN"))]
            [(process.ErrProcessChild error)
              (io.panic (process.error-message error))])
          (run-concurrent)
          (test.assert-i64-eq
            (syscall 13 17 old-address 0 8)
            0
            "restore launcher SIGCHLD"))))))

(cfg
  (not windows)
  (unsafe
    (define (check-sigchld) : i64
      (unsafe
        (let
          [action : (Array i64 4) (make-array i64 4)]
          (test.assert-i64-eq
            (syscall 13 17 0 (cast (ptr->int (__tl_array-data action)) : i64) 8)
            0
            "query target SIGCHLD disposition")
          (test.assert-i64-eq
            (array-ref action 0)
            1
            "target sees SIG_IGN after exec")
          27)))))

(cfg
  (not windows)
  (define (run-late-drain) : unit
    (match (launch "late-drain")
      [(process.OkProcessChild child)
        (with
          ([owner child process.cleanup-process-child])
          (let
            [worker : i64 (target-handle "late-drain" "worker")]
            [grandchild : i64 (target-handle "late-drain" "grandchild")]
            (write-marker (marker "late-drain" "release") "go")
            (match (process.wait (&mut owner))
              [(process.ErrProcessOutput (process.ProcessWaitFailed detail))
                (test.assert-true
                  (string.contains detail "-110")
                  "drain deadline")]
              [_ (io.panic "expected recoverable drain timeout")])
            (assert-running grandchild)
            (write-marker (marker "late-drain" "release-late") "go")
            (match (process.terminate-and-wait (&mut owner))
              [(process.OkProcessOutput output) (assert-output output 23)]
              [(process.ErrProcessOutput error)
                (io.panic (process.error-message error))])
            (assert-drained worker)
            (assert-drained grandchild)
            (assert-consumed (&mut owner))))]
      [(process.ErrProcessChild error) (io.panic (process.error-message error))])
    (fs.remove-file-status (marker "late-drain" "release-late"))
    (clear-markers "late-drain")))

(cfg
  (not windows)
  (define (run-capture-late-drain [private? : bool]) : unit
    (let
      [before : i64 (handle-count)]
      (cfg
        process-linux-test-hooks
        (begin
          (hooks.reset!)
          (hooks.fail-on! runtime.process-linux-syscall-kill 1 1)))
      (match (launch-capture-with-channel "late-drain" 16384 16384 private?)
        [(process.OkProcessChild child)
          (with
            ([owner child process.cleanup-process-child])
            (let
              [worker : i64 (target-handle "late-drain" "worker")]
              [grandchild : i64 (target-handle "late-drain" "grandchild")]
              [active-handles : i64 (handle-count)]
              (write-marker (marker "late-drain" "release") "go")
              (cfg
                process-linux-test-hooks
                (match (process.wait-for-capture (&mut owner) 5000)
                  [(process.ProcessCaptureWaitErr
                      (process.ProcessCaptureProcessFailed
                        (process.ProcessWaitFailed detail)))
                    (test.assert-true
                      (string.contains detail "terminate failed (-1)")
                      "report rejected group kill after leader exit")]
                  [_ (io.panic "expected retryable group kill failure")]))
              (match (process.wait-for-capture (&mut owner) 5000)
                [(process.ProcessCaptureWaitErr
                    (process.ProcessCaptureProcessFailed
                      (process.ProcessWaitFailed detail)))
                  (test.assert-true
                    (string.contains detail "containment drain failed (-110)")
                    "bounded wait reports the retryable drain deadline")]
                [_ (io.panic "expected recoverable bounded drain timeout")])
              (assert-running grandchild)
              (let
                [sizes : runtime.ProcessCaptureSizes
                  (match (process.capture-sizes (&mut owner))
                    [(process.ProcessCaptureSizesReady sizes) sizes]
                    [_ (io.panic "sample retained captures while draining")])]
                (when
                  private?
                  (test.assert-i64-eq
                    (handle-count)
                    active-handles
                    "retry retains the private launch handles"))
                (write-marker (marker "late-drain" "release-late") "go")
                (match (process.terminate-and-wait-capture (&mut owner))
                  [(process.ProcessCaptureReady output)
                    (test.assert-i64-eq
                      output.status
                      23
                      "retry preserves direct status")
                    (test.assert-true
                      (and
                        (>= output.stdout.observed sizes.stdout-bytes)
                        (>= output.stderr.observed sizes.stderr-bytes))
                      "retry includes bytes written during drain")
                    (test.assert-true
                      (and
                        (= output.stdout.observed output.stdout.retained)
                        (= output.stderr.observed output.stderr.retained))
                      "both bounded captures are complete")]
                  [_ (io.panic "expected completed capture after drain retry")]))
              (assert-drained worker)
              (assert-drained grandchild)
              (assert-consumed (&mut owner))))]
        [(process.ErrProcessChild error)
          (io.panic (process.error-message error))])
      (test.assert-i64-eq
        (handle-count)
        before
        "bounded drain releases resources")
      (fs.remove-file-status (marker "late-drain" "release-late"))
      (clear-markers "late-drain")
      (cfg process-linux-test-hooks (hooks.reset!)))))

(cfg
  process-windows-test-hooks
  (unsafe
    (define (run-early-owner-exit) : unit
      (unsafe
        ;; The gate sets TEMP and TMP to its fresh capture directory.
        (let
          [candidate : String
            (str_cat.str-cat
              (fs.temp-root)
              "/tlp"
              (string.int->string (fs.process-id))
              "-"
              (string.int->string runtime.windows-capture-sequence)
              ".tmp")]
          (write-marker (string.copy (& candidate)) "existing")
          (test.assert-i64-eq
            (process.result-status-or (process.output (stdin-test-command)) -1)
            17
            "capture creation retries a name collision")
          (test.assert-string-eq
            (& (read-marker (string.copy (& candidate))))
            "existing"
            "capture collision preserves the existing file")
          (test.assert-i64-eq
            (fs.remove-file-status candidate)
            0
            "remove collision fixture"))
        (match (process.output
          (process.command
            (io.arg 0)
            (process.args-single "exit-during-capture")))
          [(process.OkProcessOutput output)
            (test.assert-i64-eq
              (process.output-status output)
              74
              "capture exists during interrupted launch")
            (let
              [name : String (process.output-stdout output)]
              (test.assert-true
                (string.contains name ".tmp")
                "capture pathname")
              (test.assert-true
                (not (io.file-exists? name))
                "owner exit removed the live capture"))]
          [(process.ErrProcessOutput error)
            (io.panic (process.error-message error))])
        (let
          [pid : i64
            (match (process.output
              (process.command
                (io.arg 0)
                (process.args-single "exit-during-create")))
              [(process.OkProcessOutput output)
                (test.assert-i64-eq
                  (process.output-status output)
                  73
                  "owner exited before resume")
                (string.>int (process.output-stdout output))]
              [(process.ErrProcessOutput error)
                (io.panic (process.error-message error))])]
          (test.assert-true (> pid 0) "owner returned the suspended target PID")
          (let
            [target : i64 (open-process 0x100000 0 (cast pid : i32))]
            (if (= target 0)
              (test.assert-i64-eq
                (cast (io.io-win-get-last-error) : i64)
                87
                "suspended process already gone")
              (begin
                (await-drain target)
                (assert-drained target)))))))))

(cfg
  windows
  (unsafe
    (define (run-held-writer [bounded? : bool]) : unit
      (unsafe
        (match (if bounded?
          (launch-capture "held-writer" 1 1)
          (launch "held-writer"))
          [(process.OkProcessChild child)
            (with
              ([owner child process.cleanup-process-child])
              (let
                [pid : i64
                  (string.>int (read-marker (marker "held-writer" "leader")))]
                [source : i64 (open-process 0x40 0 (cast pid : i32))]
                [writer : i64
                  (string.>int (read-marker (marker "held-writer" "handle")))]
                [copy : i64 0]
                (test.assert-true
                  (!= source 0)
                  "open leader for DuplicateHandle")
                (test.assert-true
                  (!=
                    (runtime.win-duplicate-handle
                      source
                      writer
                      (get-current-process)
                      (ptr-addr-of copy)
                      0
                      0
                      2)
                    0)
                  "hold a capture writer outside the Job")
                (test.assert-true (!= (close-handle source) 0) "close leader")
                (if bounded?
                  (match (process.wait-for-capture (&mut owner) 5000)
                    [(process.ProcessCaptureWaitErr
                        (process.ProcessCaptureReadbackFailed
                          (runtime.CaptureStdout)
                          (runtime.CaptureWriterExclusionFailed code)))
                      (test.assert-i64-eq
                        code
                        -32
                        "leaked writer sharing violation")]
                    [_ (io.panic "expected typed writer exclusion failure")])
                  (match (process.terminate-and-wait (&mut owner))
                    [(process.ErrProcessOutput
                        (process.ProcessWaitFailed detail))
                      (test.assert-true
                        (string.contains
                          detail
                          "ReOpenFile(exclude capture writers) failed (32)")
                        "outstanding writer prevents readback")]
                    [_ (io.panic "expected capture sharing violation")]))
                (test.assert-true
                  (!= (close-handle copy) 0)
                  "release retained writer")
                (assert-consumed (&mut owner))))]
          [(process.ErrProcessChild error)
            (io.panic (process.error-message error))])
        (fs.remove-file-status (marker "held-writer" "handle"))
        (clear-markers "held-writer")))))

(define (leave-live-child) : never
  (cfg
    process-linux-test-hooks
    (begin
      (hooks.reset!)
      (hooks.fail-on! runtime.process-linux-syscall-kill 1 1)))
  (match (launch "orphaned")
    [(process.OkProcessChild child)
      (with
        ([_owner child process.cleanup-process-child])
        (read-marker (marker "orphaned" "release-owner"))
        (io.platform-exit 71))]
    [(process.ErrProcessChild error) (io.panic (process.error-message error))]))

(define (await-drain [handle : i64]) : unit
  (unsafe
    (cfg
      windows
      (test.assert-i64-eq
        (cast (wait-single handle 5000) : i64)
        0
        "drain after owner exits")
      (let
        [attempt : i64 0]
        (while (and (< attempt 1000) (!= (syscall 62 handle 0) -3))
          (let
            [_slept : time.ResultTimeUnit (time.sleep-ms 5)]
            unit)
          (set! attempt (+ attempt 1)))))))

(define (run-force-after-natural) : unit
  (let
    [before : i64 (handle-count)]
    (match (launch "boundary")
      [(process.OkProcessChild child)
        (with
          ([owner child process.cleanup-process-child])
          (let
            [leader : i64 (target-handle "boundary" "leader")]
            [worker : i64 (target-handle "boundary" "worker")]
            [grandchild : i64 (target-handle "boundary" "grandchild")]
            (write-marker (marker "boundary" "release") "go")
            (await-drain leader)
            (assert-drained leader)
            (match (process.terminate-and-wait (&mut owner))
              [(process.OkProcessOutput output) (assert-output output 23)]
              [(process.ErrProcessOutput error)
                (io.panic (process.error-message error))])
            (assert-consumed (&mut owner))
            (assert-drained worker)
            (assert-drained grandchild)))]
      [(process.ErrProcessChild error) (io.panic (process.error-message error))])
    (test.assert-i64-eq
      (handle-count)
      before
      "natural exit at force boundary releases resources")
    (clear-markers "boundary")))

(define (run-owner-exit) : unit
  (let
    [before : i64 (handle-count)]
    (match (process.start
      (process.command (io.arg 0) (process.args-single "leave-live-child")))
      [(process.OkProcessChild child)
        (with
          ([owner child process.cleanup-process-child])
          (let
            [leader : i64 (target-handle "orphaned" "leader")]
            [worker : i64 (target-handle "orphaned" "worker")]
            [grandchild : i64 (target-handle "orphaned" "grandchild")]
            (write-marker (marker "orphaned" "release-owner") "go")
            (test.assert-i64-eq
              (process.result-status-or (process.wait (&mut owner)) -1)
              71
              "owner exited without running cleanup")
            (await-drain leader)
            (await-drain worker)
            (await-drain grandchild)
            (assert-drained leader)
            (assert-drained worker)
            (assert-drained grandchild)))]
      [(process.ErrProcessChild error) (io.panic (process.error-message error))])
    (test.assert-i64-eq (handle-count) before "owner exit releases handles")
    (clear-markers "orphaned")
    (fs.remove-file-status (marker "orphaned" "release-owner"))
    unit))

(define (run-capture-limit) : unit
  (let
    [before : i64 (handle-count)]
    (match (launch-capture "tree-limit" 3 2)
      [(process.OkProcessChild child)
        (with
          ([owner child process.cleanup-process-child])
          (let
            [leader : i64 (target-handle "tree-limit" "leader")]
            [worker : i64 (target-handle "tree-limit" "worker")]
            [grandchild : i64 (target-handle "tree-limit" "grandchild")]
            (assert-running leader)
            (assert-running worker)
            (assert-running grandchild)
            (match (process.wait-for-capture (&mut owner) 5000)
              [(process.ProcessCaptureOutputLimit output)
                (test.assert-i64-eq
                  output.status
                  (cfg windows 1 137)
                  "tree leader forced status")
                (test.assert-true
                  (> output.stdout.observed 3)
                  "descendant stdout exceeded bound")
                (test.assert-true
                  (> output.stderr.observed 2)
                  "descendant stderr exceeded bound")
                (test.assert-i64-eq
                  (byte_buf.length (& output.stdout.bytes))
                  3
                  "tree stdout prefix")
                (test.assert-i64-eq
                  (byte_buf.length (& output.stderr.bytes))
                  2
                  "tree stderr prefix")]
              [_ (io.panic "expected output limit on a live process tree")])
            (assert-drained leader)
            (assert-drained worker)
            (assert-drained grandchild)))]
      [(process.ErrProcessChild error) (io.panic (process.error-message error))])
    (test.assert-i64-eq
      (handle-count)
      before
      "tree capture releases all resources")
    (clear-markers "tree-limit")))

(cfg
  (any process-linux-test-hooks process-windows-test-hooks)
  (define (run-finalize-fault
    [operation : i64]
    [cleanup : i64]
    [message : (& str)]) : unit
    (let
      [before : i64 (handle-count)]
      (match (launch "finalize-fault")
        [(process.OkProcessChild child)
          (with
            ([owner child process.cleanup-process-child])
            (let
              [leader : i64 (target-handle "finalize-fault" "leader")]
              [worker : i64 (target-handle "finalize-fault" "worker")]
              [grandchild : i64 (target-handle "finalize-fault" "grandchild")]
              (cfg
                windows
                (runtime.windows-test-arm operation 1 cleanup)
                (begin
                  (hooks.reset!)
                  (hooks.fail-on! operation 1 5)
                  (when (!= cleanup 0) (hooks.fail-second-on! cleanup 1 9))))
              (write-marker (marker "finalize-fault" "release") "go")
              (match (process.wait-for (&mut owner) 5000)
                [(process.ProcessWaitErr (process.ProcessWaitFailed detail))
                  (unless
                    (string.contains detail message)
                    (io.panic
                      (str_cat.str-cat "unexpected finalization error: " detail)))]
                [_ (io.panic "expected contained wait error")])
              (assert-consumed (&mut owner))
              (assert-drained leader)
              (assert-drained worker)
              (assert-drained grandchild)))]
        [(process.ErrProcessChild error)
          (io.panic (process.error-message error))])
      (test.assert-i64-eq
        (handle-count)
        before
        "failed finalization releases resources")
      (clear-markers "finalize-fault"))))

(define (assert-spawn-failed
  [result : process.ResultProcessChild]
  [message : (& str)]) : unit
  (match result
    [(process.ErrProcessChild (process.ProcessSpawnFailed detail))
      (unless
        (string.contains detail message)
        (io.panic (str_cat.str-cat "unexpected spawn error: " detail)))]
    [(process.ErrProcessChild error) (io.panic (process.error-message error))]
    [(process.OkProcessChild child)
      (with
        ([owner child process.cleanup-process-child])
        (io.panic "injected launch unexpectedly succeeded"))]))

(define (missing-test-command) : process.ProcessCommand
  (process.command
    "./missing-process-containment-executable"
    (process.args-empty)))

(define (run-faults) : unit
  (let
    [before : i64 (handle-count)]
    (cfg
      process-linux-test-hooks
      (begin
        (hooks.reset!)
        (hooks.child-fail-on! runtime.process-linux-child-syscall-setpgid 1)
        (assert-spawn-failed (launch "failed") "child setup")
        (hooks.reset!)
        (hooks.fail-on! runtime.process-linux-syscall-vfork 1 11)
        (assert-spawn-failed (launch "failed") "spawn")
        (hooks.reset!)))
    (cfg
      process-windows-test-hooks
      (begin
        (runtime.windows-test-arm 40 1 0)
        (assert-spawn-failed (launch "failed") "CreateJobObjectA")
        (runtime.windows-test-arm 41 1 0)
        (assert-spawn-failed (launch "failed") "SetInformationJobObject")
        (runtime.windows-test-arm 42 1 0)
        (assert-spawn-failed
          (launch "failed")
          "UpdateProcThreadAttribute(job list)")
        (runtime.windows-test-arm 43 1 0)
        (assert-spawn-failed (launch "failed") "ResumeThread")))
    (assert-spawn-failed
      (process.start-contained (missing-test-command))
      (cfg windows "CreateProcessA" "spawn failed"))
    (cfg
      (not windows)
      (unsafe
        (test.assert-i64-eq
          (syscall 61 -1 0 0x40000001 0)
          -10
          "all targets and private supervisor clones were reaped")))
    (test.assert-true
      (not (io.file-exists? (marker "failed" "leader")))
      "failed setup never ran user code")
    (test.assert-i64-eq
      (handle-count)
      before
      "failed launch releases all resources")))

(define (stdin-test-command) : process.ProcessCommand
  (process.command-with-stdin
    (process.command (io.arg 0) (process.args-single "read-input"))
    (byte_buf.to-string (byte_buf.from-array (__tl_make-array u8 262144)))))

(define (stdin-status) : i64
  (match (process.start-contained (stdin-test-command))
    [(process.OkProcessChild child)
      (with
        ([owner child process.cleanup-process-child])
        (process.result-status-or (process.wait (&mut owner)) -1))]
    [(process.ErrProcessChild error) (io.panic (process.error-message error))]))

(define (check-stdin) : unit
  (test.assert-i64-eq
    (stdin-status)
    17
    "contained stdin writes the full payload and delivers EOF"))

(cfg
  windows
  (define (initialize-windows-launch-paths) : unit
    ;; Win32 retains process-lifetime handles on the first launch with a
    ;; pipe and on the first real launch failure. Warm the shared paths
    ;; through synchronous output before taking any Job handle baselines.
    (test.assert-i64-eq
      (process.result-status-or (process.output (stdin-test-command)) -1)
      17
      "initialize Win32 process and pipe APIs")
    (match (process.output (missing-test-command))
      [(process.ErrProcessOutput (process.ProcessSpawnFailed detail))
        (test.assert-true
          (string.contains detail "CreateProcessA")
          "initialize Win32 failed launch path")]
      [_ (io.panic "expected missing executable to fail")])))

(cfg
  (not (any process-linux-test-hooks process-windows-test-hooks))
  (define (parallel-stdin-task) : i64
    (read-marker "parallel-start")
    (stdin-status)))

(cfg
  (not (any process-linux-test-hooks process-windows-test-hooks))
  (define (check-parallel-start) : unit
    (match (launch_thread.spawn
      (lambda () : i64
        (parallel-stdin-task)))
      [(launch_thread.I64SpawnOk first)
        (match (launch_thread.spawn
          (lambda () : i64
            (parallel-stdin-task)))
          [(launch_thread.I64SpawnOk second)
            (write-marker "parallel-start" "go")
            (test.assert-i64-eq
              (launch_thread.join-value-or (launch_thread.join first) -1)
              17
              "first native launcher thread")
            (test.assert-i64-eq
              (launch_thread.join-value-or (launch_thread.join second) -1)
              17
              "second native launcher thread")
            (fs.remove-file-status "parallel-start")
            unit]
          [(launch_thread.I64SpawnErr message) (io.panic message)])]
      [(launch_thread.I64SpawnErr message) (io.panic message)])))

(define (read-input) : i64
  (let
    [payload : byte_buf.ByteBuf (io.read-stdin-bytes 262144)]
    [trailing : byte_buf.ByteBuf (io.read-stdin-bytes 1)]
    (if (and (= (byte_buf.len payload) 262144) (byte_buf.empty? trailing))
      17
      18)))

(define (read-input-delayed [name : (& str)]) : i64
  (publish-pid name "leader")
  (read-marker (marker name "release"))
  (read-input))

(cfg
  process-linux-test-hooks
  (define (run-linux-eperm-stdin) : unit
    (let
      [before : i64 (handle-count)]
      [command : process.ProcessCommand
        (process.command-with-stdin
          (process.command
            (io.arg 0)
            (process.args-cons
              "read-input-delayed"
              (process.args-single "eperm-stdin")))
          (byte_buf.to-string (byte_buf.from-array (__tl_make-array u8 262144))))]
      (hooks.reset!)
      (hooks.fail-on! runtime.process-linux-syscall-kill 1 1)
      (match (process.start-contained command)
        [(process.OkProcessChild child)
          (with
            ([owner child process.cleanup-process-child])
            (let
              [leader : i64 (target-handle "eperm-stdin" "leader")]
              (let
                [_slept : time.ResultTimeUnit (time.sleep-ms 20)]
                unit)
              (match (process.terminate-and-wait (&mut owner))
                [(process.ErrProcessOutput (process.ProcessWaitFailed detail))
                  (test.assert-true
                    (string.contains detail "terminate failed (-1)")
                    "EPERM rejection preserves native failure")]
                [_ (io.panic "expected EPERM rejection at group kill")])
              (assert-running leader)
              (write-marker (marker "eperm-stdin" "release") "go")
              (match (process.wait (&mut owner))
                [(process.OkProcessOutput output)
                  (test.assert-i64-eq
                    (process.output-status output)
                    17
                    "ordinary wait completes stdin pumping after EPERM")]
                [(process.ErrProcessOutput error)
                  (io.panic (process.error-message error))])
              (assert-consumed (&mut owner))
              (assert-drained leader)))]
        [(process.ErrProcessChild error)
          (io.panic (process.error-message error))])
      (hooks.reset!)
      (test.assert-i64-eq
        (handle-count)
        before
        "EPERM stdin recovery releases resources")
      (fs.remove-file-status (marker "eperm-stdin" "leader"))
      (fs.remove-file-status (marker "eperm-stdin" "release"))
      unit)))

(cfg
  process-windows-test-hooks
  (define (run-windows-seal-recovery [op : i64] [expected : (& str)]) : unit
    (let
      [before : i64 (handle-count)]
      [command : process.ProcessCommand
        (process.command
          (io.arg 0)
          (process.args-cons
            "seal-leader"
            (process.args-single "seal-recovery")))]
      (match (process.start-contained command)
        [(process.OkProcessChild child)
          (with
            ([owner child process.cleanup-process-child])
            (let
              [leader : i64 (target-handle "seal-recovery" "leader")]
              [worker : i64 (target-handle "seal-recovery" "worker")]
              [grandchild : i64 (target-handle "seal-recovery" "grandchild")]
              (runtime.windows-test-arm op 1 0)
              (match (process.terminate-and-wait (&mut owner))
                [(process.ErrProcessOutput (process.ProcessWaitFailed detail))
                  (test.assert-true
                    (string.contains detail expected)
                    "post-seal drain failure preserves native error")]
                [_ (io.panic "expected post-seal drain failure")])
              (test.assert-i64-eq
                runtime.windows-test-operation
                0
                "post-seal drain fault fired")
              (assert-running leader)
              (assert-running worker)
              (assert-running grandchild)
              (write-marker (marker "seal-recovery" "spawn-next") "go")
              (read-marker (marker "seal-recovery" "spawned"))
              (let
                [spawned : i64 (target-handle "seal-recovery" "after-seal")]
                (assert-running spawned)
                (match (process.terminate-and-wait (&mut owner))
                  [(process.OkProcessOutput output) (assert-output output 1)]
                  [(process.ErrProcessOutput error)
                    (io.panic (process.error-message error))])
                (assert-consumed (&mut owner))
                (assert-drained leader)
                (assert-drained worker)
                (assert-drained grandchild)
                (assert-drained spawned))))]
        [(process.ErrProcessChild error)
          (io.panic (process.error-message error))])
      (test.assert-i64-eq
        (handle-count)
        before
        "post-seal recovery releases resources")
      (fs.remove-file-status (marker "seal-recovery" "after-seal"))
      (fs.remove-file-status (marker "seal-recovery" "spawn-next"))
      (fs.remove-file-status (marker "seal-recovery" "spawned"))
      (clear-markers "seal-recovery"))))

(cfg
  process-windows-test-hooks
  (define (run-windows-drop-after-leader-exit [op : i64] [expected : (& str)]) : unit
    (let
      [before : i64 (handle-count)]
      (match (launch "drop-exited-leader")
        [(process.OkProcessChild child)
          (let
            [leader : i64 (target-handle "drop-exited-leader" "leader")]
            [worker : i64 (target-handle "drop-exited-leader" "worker")]
            [grandchild : i64 (target-handle "drop-exited-leader" "grandchild")]
            (with
              ([owner child process.cleanup-process-child])
              (write-marker (marker "drop-exited-leader" "release") "go")
              (await-drain leader)
              (assert-drained leader)
              (assert-running worker)
              (assert-running grandchild)
              (runtime.windows-test-arm op 1 0)
              (match (process.wait (&mut owner))
                [(process.ErrProcessOutput (process.ProcessWaitFailed detail))
                  (test.assert-true
                    (string.contains detail expected)
                    "wait retains ownership on drain preparation failure")]
                [_ (io.panic "expected drain preparation failure")])
              (test.assert-i64-eq
                runtime.windows-test-operation
                0
                "wait consumed injected drain preparation fault")
              (assert-running worker)
              (assert-running grandchild)
              (runtime.windows-test-arm op 1 0)
              unit)
            (test.assert-i64-eq
              runtime.windows-test-operation
              0
              "drop consumed injected drain preparation fault")
            (assert-drained worker)
            (assert-drained grandchild))]
        [(process.ErrProcessChild error)
          (io.panic (process.error-message error))])
      (test.assert-i64-eq
        (handle-count)
        before
        "drop after leader exit releases resources")
      (clear-markers "drop-exited-leader"))))

(define (main) : i64
  (cond
    [(= (io.arg-count) 1)
      (cfg windows (initialize-windows-launch-paths) unit)
      (run-concurrent)
      (cfg
        windows
        (run-concurrent)
        (unsafe
          (run-ignored-sigchld)))
      (run-owner-exit)
      (cfg
        windows
        (unsafe
          (run-held-writer false)
          (run-held-writer true)))
      (cfg
        windows
        (for [_attempt (iterator.range 0 6)]
          (run-bounded "race-natural" false 0)
          (test.assert-i64-eq
            (fs.remove-file-status (marker "race-natural" "racing"))
            0
            "remove race marker")
          (run-bounded "race-forced" true 0)
          (test.assert-i64-eq
            (fs.remove-file-status (marker "race-forced" "racing"))
            0
            "remove race marker")
          unit))
      (cfg
        process-windows-test-hooks
        (unsafe
          (run-early-owner-exit)))
      (cfg (not windows) (run-late-drain))
      (cfg (not windows) (run-capture-late-drain false))
      (cfg process-linux-test-hooks (run-capture-late-drain true))
      (run-bounded "bounded-natural" false 0)
      (run-bounded "bounded-forced" true 25)
      (run-force-after-natural)
      (run-capture-limit)
      (cfg
        (any process-linux-test-hooks process-windows-test-hooks)
        (begin
          (run-recoverable-faults)
          (run-partial-drain false)
          (run-partial-drain true)))
      (cfg
        process-windows-test-hooks
        (begin
          (run-bounded-partial-drain false false false)
          (run-bounded-partial-drain true false false)
          (run-bounded-partial-drain true true false)
          (run-bounded-partial-drain false false true)
          (run-bounded-partial-drain true true true)))
      (cfg
        (any process-linux-test-hooks process-windows-test-hooks)
        (check-stdin)
        (check-parallel-start))
      (run-faults)
      (cfg
        process-windows-test-hooks
        (begin
          (run-windows-seal-recovery
            50
            "QueryInformationJobObject(process IDs)")
          (run-windows-seal-recovery 51 "HeapAlloc(job members)")
          (run-windows-seal-recovery 52 "OpenProcess(job member)")
          (run-windows-drop-after-leader-exit
            50
            "QueryInformationJobObject(process IDs)")
          (run-windows-drop-after-leader-exit 51 "HeapAlloc(job members)")
          (run-finalize-fault 44 0 "TerminateJobObject")
          (run-finalize-fault 45 0 "QueryInformationJobObject")
          (run-finalize-fault 47 0 "LockFileEx(capture)")
          (run-finalize-fault 20 0 "SetFilePointerEx(end)")
          (run-finalize-fault
            19
            24
            "GetExitCodeProcess failed (1234); cleanup: CloseHandle(job) failed (1235)")))
      (cfg
        process-linux-test-hooks
        (begin
          (run-linux-eperm-stdin)
          (hooks.reset!)
          (run-finalize-fault
            runtime.process-linux-syscall-capture-seek
            0
            "stdout capture")
          (hooks.reset!)
          (run-finalize-fault
            runtime.process-linux-syscall-wait
            runtime.process-linux-syscall-close
            "wait failed; cleanup: close failed (-9)")
          (hooks.reset!)))
      0]
    [(string.eq (io.arg 1) "check-sigchld")
      (cfg
        windows
        1
        (unsafe
          (check-sigchld)))]
    [(string.eq (io.arg 1) "seal-leader")
      (cfg windows (run-seal-leader (io.arg 2)) 1)]
    [(string.eq (io.arg 1) "read-input-delayed")
      (read-input-delayed (io.arg 2))]
    [(string.eq (io.arg 1) "exit-during-capture")
      (cfg
        process-windows-test-hooks
        (begin
          (runtime.windows-test-arm 49 1 0)
          (assert-spawn-failed
            (launch "early-capture")
            "owner should exit during capture creation")
          0)
        0)]
    [(string.eq (io.arg 1) "exit-during-create")
      (cfg
        process-windows-test-hooks
        (begin
          (runtime.windows-test-arm 46 1 0)
          (assert-spawn-failed
            (launch "early-exit")
            "owner should exit during creation")
          0)
        0)]
    [(string.eq (io.arg 1) "race-writer")
      (io.print "racing writer")
      (io.print-error "racing writer")
      (unless
        (io.file-exists? (marker (io.arg 2) "racing"))
        (write-marker (marker (io.arg 2) "racing") "ready"))
      0]
    [(string.eq (io.arg 1) "leave-live-child") (leave-live-child)]
    [(string.eq (io.arg 1) "read-input") (read-input)]
    [(string.eq (io.arg 1) "leader") (run-leader (io.arg 2))]
    [else (run-worker (io.arg 2) (io.arg 1))]))