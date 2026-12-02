(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.process)
(import stdlib.process_runtime as runtime)
(import stdlib.string)
(import stdlib.test)
(import stdlib.time)
(cfg
  process-linux-test-hooks
  (import tests.integration.process_runtime_linux_hooks as hooks))

(cfg
  windows
  (unsafe
    (extern (current-process) : i64 (:symbol "GetCurrentProcess"))))

(cfg
  windows
  (unsafe
    (extern (get-handle-count [process : i64] [count : (MutPtr i32)]) : i32 (:symbol "GetProcessHandleCount"))))

(cfg
  (all windows process-windows-test-hooks)
  (unsafe
    (extern (get-standard-handle [stream : i32]) : i64 (:symbol "GetStdHandle"))))

(cfg
  (all windows process-windows-test-hooks)
  (unsafe
    (extern (set-end-of-file [handle : i64]) : i32 (:symbol "SetEndOfFile"))))

(define (handle-count) : i64
  (cfg
    windows
    (unsafe
      (let
        [count : i32 0]
        (test.assert-true
          (!= (get-handle-count (current-process) (ptr-addr-of count)) 0)
          "count handles")
        (cast count : i64)))
    (string.string-length (fs.read-dir "/proc/self/fd"))))

(define (now) : i64
  (let
    [ms : i64 (time.ms-or (time.monotonic-ms) -1)]
    (test.assert-true (>= ms 0) "monotonic clock")
    ms))

(define (pause [ms : i64]) : unit
  (let
    [_slept : time.ResultTimeUnit (time.sleep-ms ms)]
    unit))

(define (emit [stdout? : bool] [first : u8] [count : i64]) : unit
  (let
    [array : (__tl_dyn-array u8) (__tl_make-array u8 count)]
    (set! (array-ref array 0) first)
    (when (>= count 3) (set! (array-ref array 2) (cast 255 : u8)))
    (let
      [bytes : byte_buf.ByteBuf (byte_buf.from-array array)]
      (if stdout?
        (io.stdout-write (byte_buf.as-bytes (& bytes)))
        (io.stderr-write (byte_buf.as-bytes (& bytes)))))))

(define overflow-release : String
  "bounded-capture-overflow.release")

(define (await-release) : unit
  (let
    [start : i64 (now)]
    (while (not (io.file-exists? (string.copy (& overflow-release))))
      (test.assert-true (< (- (now) start) 10000) "release live writer")
      (pause 2))))

(cfg
  (any process-linux-test-hooks process-windows-test-hooks)
  (define (shrink-stdout) : unit
    (unsafe
      (cfg
        windows
        (let
          [handle : i64 (get-standard-handle -11)]
          [position : i64 0]
          (test.assert-true
            (!=
              (runtime.win-set-file-pointer-ex
                handle
                3
                (ptr-addr-of position)
                0)
              0)
            "seek captured stdout")
          (test.assert-true
            (!= (set-end-of-file handle) 0)
            "truncate captured stdout"))
        (test.assert-i64-eq (syscall 77 1 3) 0 "truncate captured stdout")))))

(define (producer [mode : String]) : i64
  (when (string.eq mode "silent") (return 23))
  (when
    (string.eq mode "one-byte")
    (emit true (cast 65 : u8) 1)
    (emit false (cast 66 : u8) 1)
    (return 23))
  ;; Publish stderr first so its complete prefix is visible even when the
  ;; parent terminates the writer at the first stdout byte.
  (emit false (cast 66 : u8) 3)
  (emit
    true
    (cast 65 : u8)
    (if (or (string.eq mode "excess") (string.eq mode "shrink"))
      4
      3))
  (cond
    [(string.eq mode "live")
      (await-release)
      (emit false (cast 67 : u8) 1)
      (time.sleep-ms 7000)
      unit]
    [(string.eq mode "shrink")
      (cfg
        (any process-linux-test-hooks process-windows-test-hooks)
        (begin
          (await-release)
          (shrink-stdout)
          (pause 7000))
        unit)]
    [(string.eq mode "hold")
      (time.sleep-ms 7000)
      unit]
    [(string.eq mode "noisy")
      (let
        [start : i64 (now)]
        (while (< (- (now) start) 7000)
          (emit true (cast 68 : u8) 1024)
          (pause 1)))]
    [else unit])
  23)

(define (bounded-start [mode : String] [stdout-cap : i64] [stderr-cap : i64]) : process.ProcessChild
  (let
    [limits : process.ProcessCaptureLimits
      (match (process.capture-limits
        stdout-cap
        stderr-cap
        (process.FailAndTerminate))
        [(process.OkProcessCaptureLimits value) value]
        [_ (io.panic "valid capture configuration")])]
    (match (process.start-bounded
      (process.command (io.arg 0) (process.args-single mode))
      (& limits))
      [(process.OkProcessChild child) child]
      [(process.ErrProcessChild error) (io.panic (process.error-message error))])))

(define (assert-prefix
  [prefix : (& runtime.ProcessCapturePrefix)]
  [first : i64]
  [observed : i64]
  [retained : i64]) : unit
  (test.assert-i64-eq prefix.observed observed "exact observed byte count")
  (test.assert-i64-eq prefix.retained retained "exact retained byte count")
  (test.assert-true
    (= prefix.exceeded (> observed retained))
    "stream-specific limit flag")
  (test.assert-i64-eq
    (byte_buf.length (& prefix.bytes))
    retained
    "binary buffer length")
  (when
    (> retained 0)
    (test.assert-i64-eq
      (cast (byte_buf.ref (& prefix.bytes) 0) : i64)
      first
      "first stream byte"))
  (when
    (> retained 1)
    (test.assert-i64-eq
      (cast (byte_buf.ref (& prefix.bytes) 1) : i64)
      0
      "binary NUL byte"))
  (when
    (> retained 2)
    (test.assert-i64-eq
      (cast (byte_buf.ref (& prefix.bytes) 2) : i64)
      255
      "non-UTF-8 byte")))

(define (assert-consumed [child : (&mut process.ProcessChild)]) : unit
  (match (process.capture-sizes child)
    [(process.ProcessCaptureSizesErr
        (process.ProcessCaptureProcessFailed (process.ProcessWaitFailed _)))
      unit]
    [_ (io.panic "expected consumed capture authority")]))

(define (assert-exact) : unit
  (with
    ([child (bounded-start "exact" 3 3) process.cleanup-process-child])
    (match (process.wait-for-capture (&mut child) 9223372036854775807)
      [(process.ProcessCaptureReady output)
        (test.assert-i64-eq output.status 23 "natural exit status")
        (assert-prefix (& output.stdout) 65 3 3)
        (assert-prefix (& output.stderr) 66 3 3)]
      [_ (io.panic "both streams exactly at cap")])
    (assert-consumed (&mut child))))

;; Wait for a native exit indication without sampling the capture files or
;; settling them. This makes the completed cap+1 case independent of timing.
(unsafe
  (define (observe-exit [child : (&mut process.ProcessChild)]) : bool
    (unsafe
      (let
        [claim : runtime.ProcessRuntimeChildClaim
          (runtime.process-runtime-child-lease (&mut child.authority))]
        (test.assert-true claim.ok "lease completed capture child")
        (let
          [observed : runtime.ProcessRuntimeChildObservation
            (runtime.process-runtime-observe-window (& claim) 10)]
          (runtime.process-runtime-child-release
            (& claim)
            (&mut child.authority)
            false)
          (match observed
            [(runtime.ProcessRuntimeChildExited) true]
            [(runtime.ProcessRuntimeChildRunning) false]
            [_ (io.panic "unexpected native exit observation failure")]))))))

(define (await-exit [child : (&mut process.ProcessChild)]) : unit
  (let
    [start : i64 (now)]
    (while (not
      (unsafe
        (observe-exit child)))
      (test.assert-true (< (- (now) start) 5000) "observe natural cap+1 exit"))))

(define (assert-completed-limit) : unit
  (with
    ([child (bounded-start "excess" 3 3) process.cleanup-process-child])
    (await-exit (&mut child))
    (match (process.terminate-and-wait-capture (&mut child))
      [(process.ProcessCaptureOutputLimit output)
        (test.assert-i64-eq
          output.status
          23
          "cap+1 preserves a completed leader's status")
        (assert-prefix (& output.stdout) 65 4 3)
        (assert-prefix (& output.stderr) 66 3 3)]
      [_ (io.panic "expected bounded completed cap+1")])
    (assert-consumed (&mut child))))

(define (await-sizes
  [child : (&mut process.ProcessChild)]
  [stdout : i64]
  [stderr : i64]) : unit
  (let
    [start : i64 (now)]
    (while (< (- (now) start) 5000)
      (match (process.capture-sizes child)
        [(process.ProcessCaptureSizesReady sizes)
          (when
            (and (= sizes.stdout-bytes stdout) (= sizes.stderr-bytes stderr))
            (return unit))]
        [_ (io.panic "sample both capture lengths")])
      (pause 2))
    (io.panic "child did not publish both prefixes")))

(define (assert-initial-sizes [child : (&mut process.ProcessChild)]) : unit
  (await-sizes child 3 3))

(define (assert-forced-status [status : i64]) : unit
  (test.assert-i64-eq status (cfg windows 1 137) "forced leader status"))

(define (assert-live-limit) : unit
  (fs.remove-file-status (& overflow-release))
  (with
    ([child (bounded-start "live" 3 3) process.cleanup-process-child])
    (assert-initial-sizes (&mut child))
    (match (process.wait-for-capture (&mut child) 0)
      [(process.ProcessCaptureTimeout live)
        (with
          ([owned live process.cleanup-process-child])
          (assert-consumed (&mut child))
          (io.write-file (& overflow-release) (byte_buf.str-as-bytes "go"))
          (let
            [start : i64 (now)]
            (match (process.wait-for-capture (&mut owned) 4500)
              [(process.ProcessCaptureOutputLimit output)
                (test.assert-true
                  (< (- (now) start) 3000)
                  "capture checkpoint wakes before original deadline")
                (assert-forced-status output.status)
                (assert-prefix (& output.stdout) 65 3 3)
                (assert-prefix (& output.stderr) 66 4 3)]
              [_ (io.panic "expected live stderr output limit")]))
          (assert-consumed (&mut owned)))]
      [_ (io.panic "zero wait transfers live child")]))
  (test.assert-i64-eq
    (fs.remove-file-status (& overflow-release))
    0
    "clean writer release file"))

(define (assert-silent) : unit
  (with
    ([silent (bounded-start "silent" 0 0) process.cleanup-process-child])
    (match (process.wait-for-capture (&mut silent) 4500)
      [(process.ProcessCaptureReady output)
        (test.assert-i64-eq output.status 23 "silent child exit status")
        (assert-prefix (& output.stdout) 0 0 0)
        (assert-prefix (& output.stderr) 0 0 0)]
      [_ (io.panic "zero caps allow a silent child")])
    (assert-consumed (&mut silent))))

(define (assert-zero-limit) : unit
  (with
    ([child (bounded-start "one-byte" 0 0) process.cleanup-process-child])
    (await-exit (&mut child))
    (match (process.wait-for-capture (&mut child) 0)
      [(process.ProcessCaptureOutputLimit output)
        (test.assert-i64-eq output.status 23 "one-byte child exit status")
        (assert-prefix (& output.stdout) 65 1 0)
        (assert-prefix (& output.stderr) 66 1 0)]
      [_ (io.panic "one byte exceeds each zero cap")])
    (assert-consumed (&mut child))))

(define (assert-noisy) : unit
  (with
    ([child (bounded-start "noisy" 0 3) process.cleanup-process-child])
    (let
      [start : i64 (now)]
      (match (process.wait-for-capture (&mut child) 4500)
        [(process.ProcessCaptureOutputLimit output)
          (test.assert-true
            (< (- (now) start) 3000)
            "zero cap interrupts noisy child")
          (assert-forced-status output.status)
          (test.assert-true
            (> output.stdout.observed 0)
            "zero cap still reports all observed bytes")
          (assert-prefix (& output.stdout) 65 output.stdout.observed 0)
          (assert-prefix (& output.stderr) 66 3 3)]
        [(process.ProcessCaptureWaitErr
            (process.ProcessCaptureProcessFailed error))
          (io.panic (process.error-message error))]
        [(process.ProcessCaptureWaitErr
            (process.ProcessCaptureObservationFailed _ code))
          (io.panic (string.int->string code))]
        [(process.ProcessCaptureWaitErr
          (process.ProcessCaptureReadbackFailed
            (runtime.CaptureStdout)
            (runtime.CaptureSizeChanged before after)))
          (io.eprintln
            "stdout grew during final readback from {} to {}"
            before
            after)
          (io.panic "expected quiescent stdout after termination")]
        [(process.ProcessCaptureWaitErr
            (process.ProcessCaptureReadbackFailed _ _))
          (io.panic "readback failed after stdout output limit")]
        [(process.ProcessCaptureReady output)
          (io.eprintln
            "ready with status {}, stdout bytes {}, stderr bytes {}"
            output.status
            output.stdout.observed
            output.stderr.observed)
          (io.panic "expected stdout output limit")]
        [(process.ProcessCaptureTimeout _)
          (io.panic "timed out waiting for stdout output limit")]
        [_ (io.panic "expected stdout output limit")]))
    (assert-consumed (&mut child))))

(define (assert-cancel [drop? : bool]) : unit
  (with
    ([child (bounded-start "hold" 3 3) process.cleanup-process-child])
    (assert-initial-sizes (&mut child))
    (if drop?
      (with
        ([_timeout
            (process.wait-for-capture (&mut child) 1)
            process.cleanup-process-capture-wait-result])
        (assert-consumed (&mut child)))
      (begin
        (match (process.terminate-and-wait-capture (&mut child))
          [(process.ProcessCaptureReady output)
            (assert-forced-status output.status)
            (assert-prefix (& output.stdout) 65 3 3)
            (assert-prefix (& output.stderr) 66 3 3)]
          [_ (io.panic "cancel with exact captured prefixes")])
        (assert-consumed (&mut child))))))

(define (assert-wrong-wait-paths) : unit
  (with
    ([child (bounded-start "hold" 3 3) process.cleanup-process-child])
    (match (process.wait-for-capture (&mut child) -1)
      [(process.ProcessCaptureWaitErr
          (process.ProcessCaptureProcessFailed
            (process.ProcessInvalidCommand _)))
        unit]
      [_ (io.panic "negative wait duration is invalid")])
    (match (process.wait (&mut child))
      [(process.ErrProcessOutput (process.ProcessInvalidCommand _)) unit]
      [_ (io.panic "legacy wait must reject a bounded child")])
    (match (process.wait-for (&mut child) 0)
      [(process.ProcessWaitErr (process.ProcessInvalidCommand _)) unit]
      [_ (io.panic "legacy bounded-duration wait must reject a capture policy")])
    (match (process.terminate-and-wait (&mut child))
      [(process.ErrProcessOutput (process.ProcessInvalidCommand _)) unit]
      [_ (io.panic "legacy terminate must reject a capture policy")])
    (assert-initial-sizes (&mut child))))

(cfg
  (any process-linux-test-hooks process-windows-test-hooks)
  (define (arm-failure [_windows-op : i64] [_linux-op : i64] [occurrence : i64]) : unit
    (cfg
      windows
      (runtime.windows-test-arm _windows-op occurrence 0)
      (begin
        (hooks.reset!)
        (hooks.fail-on! _linux-op occurrence 5)))))

(cfg
  (any process-linux-test-hooks process-windows-test-hooks)
  (define (assert-limit-retry) : unit
    (fs.remove-file-status (& overflow-release))
    ;; The Linux fault belongs to the supervisor's forked state.
    (cfg (not windows) (arm-failure 44 runtime.process-linux-syscall-kill 1))
    (with
      ([child (bounded-start "shrink" 3 3) process.cleanup-process-child])
      (await-sizes (&mut child) 4 3)
      (cfg windows (arm-failure 44 runtime.process-linux-syscall-kill 1))
      (match (process.wait-for-capture (&mut child) 0)
        [(process.ProcessCaptureWaitErr
            (process.ProcessCaptureProcessFailed
              (process.ProcessWaitFailed detail)))
          (test.assert-true
            (string.contains
              detail
              (cfg windows "TerminateJobObject" "terminate failed (-5)"))
            "preserve the native termination error")]
        [_ (io.panic "expected termination failure after a live capture limit")])
      (io.write-file (& overflow-release) (byte_buf.str-as-bytes "go"))
      (await-sizes (&mut child) 3 3)
      (match (process.wait-for-capture (&mut child) 0)
        [(process.ProcessCaptureOutputLimit output)
          (assert-forced-status output.status)
          (assert-prefix (& output.stdout) 65 3 3)
          (assert-prefix (& output.stderr) 66 3 3)]
        [_ (io.panic "retry retains the crossed limit after the file shrinks")])
      (assert-consumed (&mut child)))
    (test.assert-i64-eq
      (fs.remove-file-status (& overflow-release))
      0
      "clean shrink release file")))

(cfg
  (any process-linux-test-hooks process-windows-test-hooks)
  (define (assert-typed-faults) : unit
    (cfg (not windows) (arm-failure 44 runtime.process-linux-syscall-kill 1))
    (with
      ([child (bounded-start "hold" 3 3) process.cleanup-process-child])
      (assert-initial-sizes (&mut child))
      (arm-failure 33 runtime.process-linux-syscall-capture-size 2)
      (match (process.wait-for-capture (&mut child) 0)
        [(process.ProcessCaptureWaitErr
            (process.ProcessCaptureObservationFailed
              (runtime.CaptureStderr)
              code))
          (test.assert-i64-eq code (cfg windows -1234 -5) "live size error")]
        [_ (io.panic "typed stderr observation failure")])
      (assert-initial-sizes (&mut child))
      (arm-failure 17 runtime.process-linux-syscall-observe 1)
      (match (process.wait-for-capture (&mut child) 0)
        [(process.ProcessCaptureWaitErr
            (process.ProcessCaptureProcessFailed
              (process.ProcessWaitFailed message)))
          (test.assert-true
            (string.contains
              message
              (cfg windows "WaitForSingleObject" "wait failed"))
            "native wait failure")]
        [_ (io.panic "typed native wait failure")])
      (cfg windows (arm-failure 44 runtime.process-linux-syscall-kill 1))
      (match (process.terminate-and-wait-capture (&mut child))
        [(process.ProcessCaptureWaitErr
            (process.ProcessCaptureProcessFailed
              (process.ProcessWaitFailed message)))
          (test.assert-true
            (string.contains
              message
              (cfg windows "TerminateJobObject" "terminate failed"))
            "native termination failure")]
        [_ (io.panic "typed native termination failure")])
      (assert-initial-sizes (&mut child))
      (arm-failure 22 runtime.process-linux-syscall-capture-read 2)
      (match (process.terminate-and-wait-capture (&mut child))
        [(process.ProcessCaptureWaitErr
            (process.ProcessCaptureReadbackFailed
              (runtime.CaptureStderr)
              (runtime.CaptureReadFailed code)))
          (test.assert-i64-eq
            code
            (cfg windows -1234 -5)
            "typed final read error")]
        [_
          (io.panic "bounded readback failure must not return a partial result")])
      (assert-consumed (&mut child)))))

(cfg
  process-windows-test-hooks
  (define (assert-lock-failure) : unit
    (with
      ([child (bounded-start "hold" 3 3) process.cleanup-process-child])
      (assert-initial-sizes (&mut child))
      (runtime.windows-test-arm 47 2 0)
      (match (process.terminate-and-wait-capture (&mut child))
        [(process.ProcessCaptureWaitErr
            (process.ProcessCaptureReadbackFailed
              (runtime.CaptureStderr)
              (runtime.CaptureLockFailed code)))
          (test.assert-i64-eq
            code
            -1234
            "each capture requires a readback lock")]
        [_ (io.panic "expected typed stderr lock failure")])
      (assert-consumed (&mut child)))))

(define (main) : i64
  (when (> (io.arg-count) 1) (return (producer (io.arg 1))))
  (test.assert-i64-eq
    (runtime.capture-checkpoint-wait-ms 0)
    0
    "poll without extending timeout")
  (test.assert-i64-eq
    (runtime.capture-checkpoint-wait-ms 9)
    9
    "respect shorter timeout")
  (test.assert-i64-eq
    (runtime.capture-checkpoint-wait-ms 9223372036854775807)
    10
    "10 ms maximum requested wait")
  ;; Load the Win32 launch paths before measuring process-lifetime handles.
  (cfg windows (assert-silent) unit)
  (let
    [before : i64 (handle-count)]
    (let
      [remaining : i64 6]
      (while (> remaining 0)
        (assert-silent)
        (assert-exact)
        (assert-completed-limit)
        (assert-zero-limit)
        (set! remaining (- remaining 1))))
    (assert-live-limit)
    (assert-noisy)
    (assert-wrong-wait-paths)
    (let
      [remaining : i64 6]
      (while (> remaining 0)
        (assert-cancel false)
        (assert-cancel true)
        (set! remaining (- remaining 1))))
    (cfg
      (any process-linux-test-hooks process-windows-test-hooks)
      (begin
        (assert-typed-faults)
        (assert-limit-retry))
      unit)
    (cfg process-windows-test-hooks (assert-lock-failure))
    (test.assert-i64-eq
      (handle-count)
      before
      "all terminal paths release each handle")
    (cfg
      (not windows)
      (unsafe
        (test.assert-i64-eq
          (syscall 61 -1 0 0x40000001 0)
          -10
          "all supervisors and children were reaped"))))
  0)