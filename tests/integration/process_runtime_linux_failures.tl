;; Deterministic Linux process execution and cleanup fault coverage. refs #7570
(import stdlib.byte_buf)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.io)
(import stdlib.process)
(import stdlib.process_runtime)
(import stdlib.profile)
(import stdlib.test)
(import stdlib.thread)
(import stdlib.time)
(import (thread.handle i64) as reservation_thread)
(import process_runtime_linux_hooks as process_linux_test_hooks)

(define process-fd-scan-limit : i64
  4096)

(define (linux-test-open-fd-count [limit : i64]) : i64
  (let
    [fd : i64 0]
    [count : i64 0]
    (while (< fd limit)
      (if (>=
        (unsafe
          (syscall 72 fd 1))
        0)
        (set! count (+ count 1))
        unit)
      (set! fd (+ fd 1)))
    count))

(define (linux-test-no-children?) : bool
  (let
    [status : (__tl_dyn-array i32) (__tl_make-array i32 1)]
    [result : i64 -4]
    (while (= result -4)
      (set!
        result
        (unsafe
          (syscall
            61
            -1
            (cast
              (ptr->int (ptr-cast (__tl_array-data status) : (Ptr u8)))
              : i64)
            1
            0))))
    (= result -10)))

(define (true-command) : process.ProcessCommand
  (process.command "/usr/bin/true" (process.args-empty)))

(define (missing-command) : process.ProcessCommand
  (process.command
    "/definitely_missing_typelisp_process_failure_gate_7570"
    (process.args-empty)))

(define (stdin-command) : process.ProcessCommand
  (process.command-with-stdin
    (process.command "/usr/bin/cat" (process.args-empty))
    "fault-gate-stdin"))

(define (cwd-command) : process.ProcessCommand
  (process.command-with-cwd (true-command) "/tmp"))

(define (printf-command [text : String]) : process.ProcessCommand
  (process.command "/usr/bin/printf" (process.args-single text)))

(define (stdout-stderr-command) : process.ProcessCommand
  (process.command
    "/bin/sh"
    (process.args-cons
      "-c"
      (process.args-single "printf closed-stdout; printf closed-stderr >&2"))))

;: Duplicate one standard descriptor above the process runtime's working range.
(define (save-standard-fd [fd : i64]) : i64
  (let
    [result : i64
      (unsafe
        (syscall 72 fd 1030 64))]
    (if (< result 0)
      (io.panic "failed to save standard descriptor")
      result)))

(define (close-standard-fd [fd : i64]) : unit
  (if (<
    (unsafe
      (syscall 3 fd))
    0)
    (io.panic "failed to close standard descriptor")
    unit))

(define (restore-standard-fd [saved : i64] [fd : i64]) : unit
  (let
    [dup-result : i64
      (unsafe
        (syscall 33 saved fd))]
    [close-result : i64
      (unsafe
        (syscall 3 saved))]
    (if (or (not (= dup-result fd)) (< close-result 0))
      (io.panic "failed to restore standard descriptor")
      unit)))

;: Close the standard descriptors selected by mask bits stdin=1, stdout=2,
;: stderr=4 while one captured process runs, then restore them before returning.
(define (output-with-closed-standard-fds
  [command : process.ProcessCommand]
  [mask : i64]) : process.ResultProcessOutput
  (let
    [close-stdin : bool (not (= (bit-and mask 1) 0))]
    [close-stdout : bool (not (= (bit-and mask 2) 0))]
    [close-stderr : bool (not (= (bit-and mask 4) 0))]
    [saved-stdin : i64
      (if close-stdin
        (save-standard-fd 0)
        -1)]
    [saved-stdout : i64
      (if close-stdout
        (save-standard-fd 1)
        -1)]
    [saved-stderr : i64
      (if close-stderr
        (save-standard-fd 2)
        -1)]
    (if close-stdin
      (close-standard-fd 0)
      unit)
    (if close-stdout
      (close-standard-fd 1)
      unit)
    (if close-stderr
      (close-standard-fd 2)
      unit)
    (let
      [result : process.ResultProcessOutput (process.output command)]
      (if close-stdin
        (restore-standard-fd saved-stdin 0)
        unit)
      (if close-stdout
        (restore-standard-fd saved-stdout 1)
        unit)
      (if close-stderr
        (restore-standard-fd saved-stderr 2)
        unit)
      result)))

(define (assert-string-owned-eq
  [actual : String]
  [expected : String]
  [label : String]) : unit
  (test.assert-string-eq (& actual) (& expected) label))

(define (assert-output-error
  [result : process.ResultProcessOutput]
  [expected : String]
  [label : String]) : unit
  (assert-string-owned-eq
    (process.result-error-message-or result "<success>")
    expected
    label))

(define (assert-child-error
  [result : process.ResultProcessChild]
  [expected : String]
  [label : String]) : unit
  (assert-string-owned-eq
    (process.child-result-error-message-or result "<success>")
    expected
    label))

(define (assert-output-ok
  [result : process.ResultProcessOutput]
  [status : i64]
  [stdout : String]
  [stderr : String]
  [label : String]) : unit
  (test.assert-true
    (process.result-output-eq? result status stdout stderr)
    label))

(define (child-or-panic [result : process.ResultProcessChild] [label : String]) : process.ProcessChild
  (match result
    [(OkProcessChild child) child]
    [(ErrProcessChild _) (io.panic label)]))

(define (assert-no-resource-growth [baseline-fds : i64] [label : String]) : unit
  (test.assert-i64-eq
    (linux-test-open-fd-count process-fd-scan-limit)
    baseline-fds
    (string.copy (& label)))
  (test.assert-true (linux-test-no-children?) label))

(define (assert-fd-open [fd : i64] [label : String]) : unit
  (test.assert-true
    (>=
      (unsafe
        (syscall 72 fd 1))
      0)
    label))

;: Every injected failure is followed by a clean success and resource proof.
(define (assert-clean-follow-up [baseline-fds : i64] [label : String]) : unit
  (process_linux_test_hooks.reset!)
  (assert-output-ok
    (process.output (true-command))
    0
    ""
    ""
    (string.copy (& label)))
  (assert-no-resource-growth baseline-fds label))

(define (assert-output-failure-followed-by-success
  [command : process.ProcessCommand]
  [expected : String]
  [baseline-fds : i64]
  [label : String]) : unit
  (assert-output-error
    (process.output command)
    expected
    (string.copy (& label)))
  (assert-clean-follow-up baseline-fds label))

(define (assert-inherit-failure-followed-by-success
  [command : process.ProcessCommand]
  [expected : String]
  [baseline-fds : i64]
  [label : String]) : unit
  (assert-output-error
    (process.inherit command)
    expected
    (string.copy (& label)))
  (assert-clean-follow-up baseline-fds label))

(define (assert-start-failure-followed-by-success
  [command : process.ProcessCommand]
  [expected : String]
  [baseline-fds : i64]
  [label : String]) : unit
  (assert-child-error (process.start command) expected (string.copy (& label)))
  (assert-clean-follow-up baseline-fds label))

(define (run-parent-faults [baseline-fds : i64]) : unit
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-pipe
    1
    24)
  (assert-output-failure-followed-by-success
    (stdin-command)
    "process: spawn failed"
    baseline-fds
    "stdin pipe failure")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-pipe
    2
    24)
  (assert-output-failure-followed-by-success
    (stdin-command)
    "process: spawn failed"
    baseline-fds
    "exec pipe failure")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-memfd
    1
    24)
  (assert-output-failure-followed-by-success
    (true-command)
    "process: spawn failed"
    baseline-fds
    "stdout memfd failure")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-memfd
    2
    24)
  (assert-output-failure-followed-by-success
    (true-command)
    "process: spawn failed"
    baseline-fds
    "stderr memfd failure")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-memfd
    2
    24)
  (process_linux_test_hooks.fail-second-on!
    process_runtime.process-linux-syscall-close
    1
    9)
  (assert-output-failure-followed-by-success
    (true-command)
    "process: spawn failed; cleanup: close failed (-9)"
    baseline-fds
    "pre-spawn primary and close cleanup failure")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-vfork
    1
    11)
  (assert-output-failure-followed-by-success
    (true-command)
    "process: spawn failed"
    baseline-fds
    "vfork failure")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-close
    1
    9)
  (assert-output-failure-followed-by-success
    (true-command)
    "process: close failed (-9)"
    baseline-fds
    "parent close failure")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-stdin-write
    1
    4)
  (assert-output-ok
    (process.output (stdin-command))
    0
    "fault-gate-stdin"
    ""
    "stdin EINTR retry")
  (assert-no-resource-growth baseline-fds "stdin EINTR resources")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.set-write-max! 2)
  (assert-output-ok
    (process.output (stdin-command))
    0
    "fault-gate-stdin"
    ""
    "stdin partial writes")
  (test.assert-true
    (>
      (process_linux_test_hooks.call-count
        process_runtime.process-linux-syscall-stdin-write)
      1)
    "stdin partial write count")
  (assert-no-resource-growth baseline-fds "stdin partial resources")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-stdin-write
    1
    5)
  (assert-output-failure-followed-by-success
    (stdin-command)
    "process: stdin failed (-5)"
    baseline-fds
    "stdin write failure")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-stdin-write
    1
    32)
  (assert-output-ok
    (process.output
      (process.command-with-stdin (true-command) "ignored-broken-pipe"))
    0
    ""
    ""
    "stdin EPIPE tolerated")
  (assert-no-resource-growth baseline-fds "stdin EPIPE resources")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-wait
    1
    4)
  (assert-output-ok (process.output (true-command)) 0 "" "" "wait EINTR retry")
  (test.assert-i64-eq
    (process_linux_test_hooks.call-count
      process_runtime.process-linux-syscall-wait)
    2
    "wait EINTR call count")
  (assert-no-resource-growth baseline-fds "wait EINTR resources")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-wait
    1
    10)
  (assert-output-failure-followed-by-success
    (true-command)
    "process: wait failed"
    baseline-fds
    "wait failure cleanup")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-stdin-write
    1
    5)
  (process_linux_test_hooks.fail-second-on!
    process_runtime.process-linux-syscall-wait
    1
    10)
  (assert-output-failure-followed-by-success
    (stdin-command)
    "process: stdin failed (-5); cleanup: wait failed (-10)"
    baseline-fds
    "primary stdin and secondary wait failure")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-close
    1
    9)
  (process_linux_test_hooks.fail-second-on!
    process_runtime.process-linux-syscall-stdin-write
    1
    5)
  (assert-output-failure-followed-by-success
    (stdin-command)
    "process: stdin failed (-5); cleanup: close failed (-9)"
    baseline-fds
    "early cleanup failure does not hide primary stdin failure"))

;; SIGPIPE (signal 13) in a Linux `sigset_t`.
(define sigpipe-bit : u64
  4096)

(define (sigset-address [set : (& (__tl_dyn-array u64))]) : i64
  (process_runtime.array-u64-addr set))

;; The calling thread's signal mask, read without changing it.
(define (thread-signal-mask) : u64
  (let
    [mask : (__tl_dyn-array u64) (__tl_make-array u64 1)]
    (test.assert-i64-eq
      (unsafe
        (syscall 14 0 0 (sigset-address (& mask)) 8))
      0
      "read thread signal mask")
    (array-ref mask 0)))

;; Replace the calling thread's signal mask.
(define (set-thread-signal-mask! [value : u64]) : unit
  (let
    [mask : (__tl_dyn-array u64) (__tl_make-array u64 1)]
    (set! (array-ref mask 0) value)
    (test.assert-i64-eq
      (unsafe
        (syscall 14 2 (sigset-address (& mask)) 0 8))
      0
      "set thread signal mask")))

;; True when SIGPIPE is pending for the calling thread or the process.
(define (sigpipe-pending?) : bool
  (let
    [pending : (__tl_dyn-array u64) (__tl_make-array u64 1)]
    (test.assert-i64-eq
      (unsafe
        (syscall 127 (sigset-address (& pending)) 8))
      0
      "read pending signals")
    (!= (bit-and (array-ref pending 0) sigpipe-bit) (cast 0 : u64))))

;; The process-wide SIGPIPE handler word (0 is SIG_DFL, 1 is SIG_IGN).
(define (sigpipe-disposition) : u64
  (let
    [action : (__tl_dyn-array u64) (__tl_make-array u64 4)]
    (test.assert-i64-eq
      (unsafe
        (syscall 13 13 0 (sigset-address (& action)) 8))
      0
      "read SIGPIPE disposition")
    (array-ref action 0)))

;; Block SIGPIPE in the calling thread and raise one on it, which stays
;; pending. Returns the prior mask.
(define (raise-blocked-sigpipe!) : u64
  (let
    [prior : u64 (thread-signal-mask)]
    (set-thread-signal-mask! (bit-or prior sigpipe-bit))
    (test.assert-i64-eq
      (unsafe
        (syscall 234 (syscall 39) (syscall 186) 13))
      0
      "raise thread SIGPIPE")
    (test.assert-true (sigpipe-pending?) "raised SIGPIPE is pending")
    prior))

;; Consume the pending SIGPIPE raised by `raise-blocked-sigpipe!` and restore
;; the thread's prior mask.
(define (discard-blocked-sigpipe! [prior : u64]) : unit
  (let
    [set : (__tl_dyn-array u64) (__tl_make-array u64 1)]
    [timeout : (__tl_dyn-array u64) (__tl_make-array u64 2)]
    (set! (array-ref set 0) sigpipe-bit)
    (test.assert-i64-eq
      (unsafe
        (syscall 128 (sigset-address (& set)) 0 (sigset-address (& timeout)) 8))
      13
      "consume pre-pending SIGPIPE")
    (set-thread-signal-mask! prior)))

(define (assert-signal-state [mask : u64] [disposition : u64] [label : String]) : unit
  (test.assert-true (= (thread-signal-mask) mask) "thread signal mask restored")
  (test.assert-true
    (= (sigpipe-disposition) disposition)
    "SIGPIPE disposition unchanged")
  (test.assert-true (not (sigpipe-pending?)) label))

;; One MiB: larger than any pipe buffer, so the write blocks until the child
;; exits without reading and then fails with EPIPE.
(define (large-stdin) : String
  (let
    [size : i64 1048576]
    [bytes : (__tl_dyn-array u8) (__tl_make-array u8 size)]
    [index : i64 0]
    (while (< index size)
      (set! (array-ref bytes index) (cast 120 : u8))
      (set! index (+ index 1)))
    (unsafe
      (string-from-bytes (io.array-const-ptr bytes) size))))

(define (epipe-command) : process.ProcessCommand
  (process.command-with-stdin (true-command) (large-stdin)))

(define (run-sigpipe-faults [baseline-fds : i64]) : unit
  (let
    [mask : u64 (thread-signal-mask)]
    [disposition : u64 (sigpipe-disposition)]
    (process_linux_test_hooks.reset!)
    (assert-output-ok (process.output (epipe-command)) 0 "" "" "real EPIPE")
    (test.assert-i64-eq
      (process_linux_test_hooks.call-count
        process_runtime.process-linux-syscall-sigtimedwait)
      1
      "real EPIPE consumes one SIGPIPE")
    (assert-signal-state mask disposition "real EPIPE leaves no SIGPIPE")
    (assert-no-resource-growth baseline-fds "real EPIPE resources")
    (process_linux_test_hooks.reset!)
    (process_linux_test_hooks.fail-on!
      process_runtime.process-linux-syscall-sigpipe-block
      1
      22)
    (assert-output-failure-followed-by-success
      (stdin-command)
      "process: stdin failed (-22)"
      baseline-fds
      "sigmask block failure")
    (process_linux_test_hooks.reset!)
    (process_linux_test_hooks.fail-on!
      process_runtime.process-linux-syscall-sigpending
      1
      14)
    (assert-output-error
      (process.output (stdin-command))
      "process: stdin failed (-14)"
      "sigpending failure")
    (test.assert-i64-eq
      (process_linux_test_hooks.call-count
        process_runtime.process-linux-syscall-stdin-write)
      0
      "sigpending failure skips the write")
    (assert-signal-state mask disposition "sigpending failure signal state")
    (assert-clean-follow-up baseline-fds "sigpending failure")
    (process_linux_test_hooks.reset!)
    (process_linux_test_hooks.fail-on!
      process_runtime.process-linux-syscall-sigmask-restore
      1
      14)
    (assert-output-failure-followed-by-success
      (stdin-command)
      "process: stdin failed (-14)"
      baseline-fds
      "sigmask restore failure")
    (assert-signal-state
      mask
      disposition
      "sigmask restore failure signal state")
    (process_linux_test_hooks.reset!)
    (process_linux_test_hooks.fail-on!
      process_runtime.process-linux-syscall-sigtimedwait
      1
      4)
    (assert-output-ok
      (process.output (epipe-command))
      0
      ""
      ""
      "sigtimedwait EINTR retry")
    (test.assert-i64-eq
      (process_linux_test_hooks.call-count
        process_runtime.process-linux-syscall-sigtimedwait)
      2
      "sigtimedwait EINTR call count")
    (assert-signal-state mask disposition "sigtimedwait EINTR signal state")
    (assert-no-resource-growth baseline-fds "sigtimedwait EINTR resources")
    (process_linux_test_hooks.reset!)
    (process_linux_test_hooks.fail-on!
      process_runtime.process-linux-syscall-sigtimedwait
      1
      22)
    (assert-output-failure-followed-by-success
      (epipe-command)
      "process: stdin failed (-22)"
      baseline-fds
      "sigtimedwait failure")
    (assert-signal-state mask disposition "sigtimedwait failure signal state")
    (process_linux_test_hooks.reset!)
    (process_linux_test_hooks.fail-on!
      process_runtime.process-linux-syscall-sigtimedwait
      1
      22)
    (process_linux_test_hooks.fail-second-on!
      process_runtime.process-linux-syscall-sigmask-restore
      1
      14)
    (assert-output-failure-followed-by-success
      (epipe-command)
      "process: stdin failed (-22); cleanup: stdin failed (-14)"
      baseline-fds
      "primary sigtimedwait and secondary restore failure")
    (assert-signal-state mask disposition "two signal failures signal state")
    (process_linux_test_hooks.reset!)
    (process_linux_test_hooks.fail-on!
      process_runtime.process-linux-syscall-close
      1
      9)
    (process_linux_test_hooks.fail-second-on!
      process_runtime.process-linux-syscall-sigpending
      1
      14)
    (assert-output-failure-followed-by-success
      (stdin-command)
      "process: stdin failed (-14); cleanup: close failed (-9)"
      baseline-fds
      "early cleanup failure does not hide primary sigpending failure")
    (assert-signal-state mask disposition "close and sigpending signal state")
    (process_linux_test_hooks.reset!)
    (let
      [prior : u64 (raise-blocked-sigpipe!)]
      (assert-output-ok
        (process.output (epipe-command))
        0
        ""
        ""
        "EPIPE with SIGPIPE already pending")
      (test.assert-i64-eq
        (process_linux_test_hooks.call-count
          process_runtime.process-linux-syscall-sigtimedwait)
        0
        "a pre-pending SIGPIPE is never consumed")
      (test.assert-true (sigpipe-pending?) "pre-pending SIGPIPE survives")
      (test.assert-true
        (= (thread-signal-mask) (bit-or prior sigpipe-bit))
        "blocked caller mask restored exactly")
      (discard-blocked-sigpipe! prior))
    (assert-signal-state mask disposition "pre-pending signal state")
    (assert-clean-follow-up baseline-fds "pre-pending SIGPIPE")))

(define (run-standard-fd-collisions [baseline-fds : i64]) : unit
  (process_linux_test_hooks.reset!)
  (assert-output-ok
    (output-with-closed-standard-fds (printf-command "closed-stdout") 2)
    0
    "closed-stdout"
    ""
    "closed caller stdout capture")
  (assert-no-resource-growth baseline-fds "closed caller stdout resources")
  (process_linux_test_hooks.reset!)
  (assert-output-ok
    (output-with-closed-standard-fds (stdout-stderr-command) 4)
    0
    "closed-stdout"
    "closed-stderr"
    "closed caller stderr capture")
  (assert-no-resource-growth baseline-fds "closed caller stderr resources")
  (process_linux_test_hooks.reset!)
  (assert-output-ok
    (output-with-closed-standard-fds (stdout-stderr-command) 3)
    0
    "closed-stdout"
    "closed-stderr"
    "capture descriptor cross-wiring")
  (assert-no-resource-growth baseline-fds "capture cross-wiring resources")
  (process_linux_test_hooks.reset!)
  (assert-output-ok
    (output-with-closed-standard-fds (stdin-command) 7)
    0
    "fault-gate-stdin"
    ""
    "stdin descriptor zero wiring")
  (assert-no-resource-growth baseline-fds "stdin descriptor zero resources"))

(define (run-child-fault
  [kind : i64]
  [command : process.ProcessCommand]
  [expected : String]
  [baseline-fds : i64]
  [label : String]) : unit
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.child-fail-on! kind 5)
  (assert-output-failure-followed-by-success
    command
    expected
    baseline-fds
    label))

(define (run-child-faults [baseline-fds : i64]) : unit
  (run-child-fault
    process_runtime.process-linux-child-syscall-close-exec-read
    (true-command)
    "process: child setup failed (-1)"
    baseline-fds
    "child close exec read")
  (run-child-fault
    process_runtime.process-linux-child-syscall-close-stdin-write
    (stdin-command)
    "process: child setup failed (-2)"
    baseline-fds
    "child close stdin write")
  (run-child-fault
    process_runtime.process-linux-child-syscall-dup-stdin
    (stdin-command)
    "process: child setup failed (-3)"
    baseline-fds
    "child dup stdin")
  (run-child-fault
    process_runtime.process-linux-child-syscall-close-stdin-read
    (stdin-command)
    "process: child setup failed (-4)"
    baseline-fds
    "child close stdin read")
  (run-child-fault
    process_runtime.process-linux-child-syscall-dup-stdout
    (true-command)
    "process: child setup failed (-5)"
    baseline-fds
    "child dup stdout")
  (run-child-fault
    process_runtime.process-linux-child-syscall-dup-stderr
    (true-command)
    "process: child setup failed (-6)"
    baseline-fds
    "child dup stderr")
  (run-child-fault
    process_runtime.process-linux-child-syscall-close-stdout
    (true-command)
    "process: child setup failed (-7)"
    baseline-fds
    "child close stdout")
  (run-child-fault
    process_runtime.process-linux-child-syscall-close-stderr
    (true-command)
    "process: child setup failed (-8)"
    baseline-fds
    "child close stderr")
  (run-child-fault
    process_runtime.process-linux-child-syscall-chdir
    (cwd-command)
    "process: child setup failed (-9)"
    baseline-fds
    "child chdir")
  (run-child-fault
    process_runtime.process-linux-child-syscall-exec
    (true-command)
    "process: spawn failed"
    baseline-fds
    "child exec failure"))

(define (run-exec-channel-faults [baseline-fds : i64]) : unit
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-exec-read
    1
    4)
  (assert-output-failure-followed-by-success
    (missing-command)
    "process: spawn failed"
    baseline-fds
    "exec read EINTR")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.set-read-max! 1)
  (assert-output-failure-followed-by-success
    (missing-command)
    "process: spawn failed"
    baseline-fds
    "exec partial reads")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-exec-read
    1
    5)
  (assert-output-failure-followed-by-success
    (true-command)
    "process: exec status failed (-5)"
    baseline-fds
    "exec read failure")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.set-marker-mode! 1)
  (assert-output-failure-followed-by-success
    (missing-command)
    "process: exec status failed (-71)"
    baseline-fds
    "partial exec record")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.set-marker-mode! 2)
  (assert-output-failure-followed-by-success
    (missing-command)
    "process: exec status failed (-71)"
    baseline-fds
    "malformed exec record")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.set-marker-mode! 3)
  (assert-output-failure-followed-by-success
    (missing-command)
    "process: exec status failed (-71)"
    baseline-fds
    "oversized exec record")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.set-marker-mode! 4)
  (assert-output-failure-followed-by-success
    (missing-command)
    "process: spawn failed"
    baseline-fds
    "partial exec record writes")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.set-marker-mode! 5)
  (assert-output-failure-followed-by-success
    (missing-command)
    "process: spawn failed"
    baseline-fds
    "interrupted exec record write"))

(define (run-capture-faults [baseline-fds : i64]) : unit
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-capture-seek
    1
    4)
  (assert-output-ok
    (process.output (printf-command "seek-eintr"))
    0
    "seek-eintr"
    ""
    "capture seek EINTR")
  (assert-no-resource-growth baseline-fds "capture seek EINTR resources")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-capture-seek
    1
    5)
  (assert-output-failure-followed-by-success
    (printf-command "seek-error")
    "process: stdout capture failed (-5)"
    baseline-fds
    "stdout seek failure")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-capture-seek
    3
    5)
  (assert-output-failure-followed-by-success
    (printf-command "stderr-seek")
    "process: stderr capture failed (-5)"
    baseline-fds
    "stderr seek failure")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.set-read-max! 1)
  (assert-output-ok
    (process.output (printf-command "partial-read"))
    0
    "partial-read"
    ""
    "capture partial reads")
  (test.assert-true
    (>
      (process_linux_test_hooks.call-count
        process_runtime.process-linux-syscall-capture-read)
      1)
    "capture partial read count")
  (assert-no-resource-growth baseline-fds "capture partial resources")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-capture-read
    1
    4)
  (assert-output-ok
    (process.output (printf-command "read-eintr"))
    0
    "read-eintr"
    ""
    "capture read EINTR")
  (assert-no-resource-growth baseline-fds "capture read EINTR resources")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-capture-read
    1
    5)
  (assert-output-failure-followed-by-success
    (printf-command "read-error")
    "process: stdout capture failed (-5)"
    baseline-fds
    "capture read failure")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-capture-read
    1
    0)
  (assert-output-failure-followed-by-success
    (printf-command "zero-progress")
    "process: stdout capture failed (-71)"
    baseline-fds
    "capture zero progress")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-capture-read
    1
    5)
  (process_linux_test_hooks.fail-second-on!
    process_runtime.process-linux-syscall-close
    3
    9)
  (assert-output-failure-followed-by-success
    (printf-command "primary-secondary")
    "process: stdout capture failed (-5); cleanup: close failed (-9)"
    baseline-fds
    "capture primary and close cleanup failure"))

(define (run-async-and-inherited-faults [baseline-fds : i64]) : unit
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-exec-read
    1
    5)
  (assert-start-failure-followed-by-success
    (true-command)
    "process: exec status failed (-5)"
    baseline-fds
    "async exec read failure")
  (process_linux_test_hooks.reset!)
  (assert-start-failure-followed-by-success
    (missing-command)
    "process: spawn failed"
    baseline-fds
    "async exec failure")
  (process_linux_test_hooks.reset!)
  (with
    ([child
        (child-or-panic
          (process.start (printf-command "async-capture"))
          "async start failed")
        process.cleanup-process-child])
    (process_linux_test_hooks.set-read-max! 1)
    (process_linux_test_hooks.fail-on!
      process_runtime.process-linux-syscall-capture-read
      1
      4)
    (assert-output-ok
      (process.wait (&mut child))
      0
      "async-capture"
      ""
      "async wait short read and EINTR")
    (assert-no-resource-growth baseline-fds "async wait resources"))
  (process_linux_test_hooks.reset!)
  (with
    ([child
        (child-or-panic
          (process.start (true-command))
          "async wait failure start failed")
        process.cleanup-process-child])
    (process_linux_test_hooks.fail-on!
      process_runtime.process-linux-syscall-wait
      1
      10)
    (assert-output-error
      (process.wait (&mut child))
      "process: wait failed"
      "async wait failure")
    (assert-output-error
      (process.wait (&mut child))
      "process: invalid or consumed child capability"
      "post-reap failure consumes owner")
    (assert-clean-follow-up baseline-fds "async wait failure cleanup"))
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-wait
    1
    4)
  (assert-output-ok
    (process.inherit (true-command))
    0
    ""
    ""
    "inherited wait EINTR")
  (assert-no-resource-growth baseline-fds "inherited wait EINTR resources")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.set-marker-mode! 1)
  (assert-inherit-failure-followed-by-success
    (missing-command)
    "process: exec status failed (-71)"
    baseline-fds
    "inherited malformed exec channel")
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on!
    process_runtime.process-linux-syscall-stdin-write
    1
    5)
  (assert-inherit-failure-followed-by-success
    (stdin-command)
    "process: stdin failed (-5)"
    baseline-fds
    "inherited stdin failure"))

(define (run-capability-filler [text : String]) : unit
  (with
    ([child
        (child-or-panic
          (process.start (printf-command (string.copy (& text))))
          "capability filler start failed")
        process.cleanup-process-child])
    (assert-output-ok
      (process.wait (&mut child))
      0
      text
      ""
      "capability filler wait")))

(define (run-child-capability-safety [baseline-fds : i64]) : unit
  (let
    [sentinel-fd : i64 (save-standard-fd 1)]
    (process_linux_test_hooks.reset!)
    (with
      ([original
          (child-or-panic
            (process.start (printf-command "capability-original"))
            "capability original start failed")
          process.cleanup-process-child]
        [copied-live
          (process.ProcessChild (box (deref original.authority)))
          process.cleanup-process-child]
        [stale
          (process.ProcessChild (box (deref original.authority)))
          process.cleanup-process-child])
      (let
        [original-pid : i64 (process_linux_test_hooks.last-child-pid)]
        [original-stdout : i64 (process_linux_test_hooks.last-child-stdout)]
        [original-stderr : i64 (process_linux_test_hooks.last-child-stderr)]
        [before-copied-wait : i64
          (process_linux_test_hooks.call-count
            process_runtime.process-linux-syscall-wait)]
        (assert-bounded-wait-error
          (process.wait-for (&mut copied-live) 0)
          "process: invalid or consumed child capability")
        (assert-output-error
          (process.terminate-and-wait (&mut copied-live))
          "process: invalid or consumed child capability"
          "copied child cannot terminate")
        (assert-output-error
          (process.wait (&mut copied-live))
          "process: invalid or consumed child capability"
          "copied live child capability")
        (test.assert-i64-eq
          (process_linux_test_hooks.call-count
            process_runtime.process-linux-syscall-wait)
          before-copied-wait
          "copied capability skipped wait syscall")
        (assert-fd-open sentinel-fd "copied capability preserved sentinel fd")
        (assert-output-ok
          (process.wait (&mut original))
          0
          "capability-original"
          ""
          "original capability wait")
        (run-capability-filler "capability-filler-1")
        (run-capability-filler "capability-filler-2")
        (run-capability-filler "capability-filler-3")
        (with
          ([replacement
              (child-or-panic
                (process.start (printf-command "capability-replacement"))
                "capability replacement start failed")
              process.cleanup-process-child])
          (let
            [before-stale-wait : i64
              (process_linux_test_hooks.call-count
                process_runtime.process-linux-syscall-wait)]
            [before-stale-read : i64
              (process_linux_test_hooks.call-count
                process_runtime.process-linux-syscall-capture-read)]
            [before-stale-close : i64
              (process_linux_test_hooks.call-count
                process_runtime.process-linux-syscall-close)]
            (test.assert-true
              (not (= (process_linux_test_hooks.last-child-pid) original-pid))
              "replacement child has distinct pid")
            (test.assert-i64-eq
              (process_linux_test_hooks.last-child-stdout)
              original-stdout
              "replacement reuses stdout descriptor number")
            (test.assert-i64-eq
              (process_linux_test_hooks.last-child-stderr)
              original-stderr
              "replacement reuses stderr descriptor number")
            (assert-bounded-wait-error
              (process.wait-for (&mut stale) 0)
              "process: invalid or consumed child capability")
            (assert-output-error
              (process.terminate-and-wait (&mut stale))
              "process: invalid or consumed child capability"
              "stale child cannot terminate")
            (assert-output-error
              (process.wait (&mut stale))
              "process: invalid or consumed child capability"
              "stale capability after slot and fd reuse")
            (test.assert-i64-eq
              (process_linux_test_hooks.call-count
                process_runtime.process-linux-syscall-wait)
              before-stale-wait
              "stale capability skipped wait syscall")
            (test.assert-i64-eq
              (process_linux_test_hooks.call-count
                process_runtime.process-linux-syscall-capture-read)
              before-stale-read
              "stale capability skipped capture read")
            (test.assert-i64-eq
              (process_linux_test_hooks.call-count
                process_runtime.process-linux-syscall-close)
              before-stale-close
              "stale capability skipped close syscall")
            (assert-fd-open
              sentinel-fd
              "stale capability preserved sentinel fd")
            (assert-output-ok
              (process.wait (&mut replacement))
              0
              "capability-replacement"
              ""
              "replacement capability remains live")))))
    (assert-fd-open sentinel-fd "capability test preserved sentinel fd")
    (close-standard-fd sentinel-fd)
    (assert-no-resource-growth baseline-fds "capability reuse resources")
    (process_linux_test_hooks.reset!)
    (with
      ([dropped
          (child-or-panic
            (process.start (printf-command "cleanup-owned-child"))
            "cleanup-owned child start failed")
          process.cleanup-process-child])
      unit)
    (assert-no-resource-growth baseline-fds "child cleanup reaps exactly once")))

(define (run-stress [remaining : i64] [baseline-fds : i64]) : unit
  (if (= remaining 0)
    unit
    (begin
      (process_linux_test_hooks.reset!)
      (process_linux_test_hooks.set-marker-mode! 1)
      (assert-output-error
        (process.output (missing-command))
        "process: exec status failed (-71)"
        "stress malformed record")
      (assert-clean-follow-up baseline-fds "stress cleanup")
      (run-stress (- remaining 1) baseline-fds))))

(define (run-metrics [baseline-fds : i64]) : unit
  (process_linux_test_hooks.reset!)
  (let
    [before-ticks : i64 (profile.now-ticks)]
    [before-alloc : i64 (profile.alloc-total)]
    [result : process.ResultProcessOutput
      (process.output (printf-command "metrics"))]
    [elapsed : i64 (- (profile.now-ticks) before-ticks)]
    [allocated : i64 (- (profile.alloc-total) before-alloc)]
    (assert-output-ok result 0 "metrics" "" "metrics output")
    (assert-no-resource-growth baseline-fds "metrics resources")
    (test.assert-i64-eq
      (process_linux_test_hooks.call-count
        process_runtime.process-linux-syscall-pipe)
      1
      "metrics pipe syscalls")
    (test.assert-i64-eq
      (process_linux_test_hooks.call-count
        process_runtime.process-linux-syscall-memfd)
      2
      "metrics memfd syscalls")
    (test.assert-i64-eq
      (process_linux_test_hooks.call-count
        process_runtime.process-linux-syscall-vfork)
      1
      "metrics vfork syscalls")
    (test.assert-i64-eq
      (process_linux_test_hooks.call-count
        process_runtime.process-linux-syscall-wait)
      1
      "metrics wait syscalls")
    (test.assert-i64-eq
      (process_linux_test_hooks.call-count
        process_runtime.process-linux-syscall-exec-read)
      1
      "metrics exec read syscalls")
    (test.assert-i64-eq
      (process_linux_test_hooks.call-count
        process_runtime.process-linux-syscall-capture-seek)
      4
      "metrics capture seek syscalls")
    (test.assert-i64-eq
      (process_linux_test_hooks.call-count
        process_runtime.process-linux-syscall-capture-read)
      1
      "metrics capture read syscalls")
    (test.assert-i64-eq
      (process_linux_test_hooks.call-count
        process_runtime.process-linux-syscall-close)
      4
      "metrics close syscalls")
    (test.assert-true (> elapsed 0) "metrics elapsed ticks")
    (test.assert-true (> allocated 0) "metrics allocated bytes")
    (io.println
      "process-linux-metrics ticks={} alloc-bytes={} fds={} zombies=0 syscalls=15"
      elapsed
      allocated
      baseline-fds)))

;; Capacity failure must precede prepare/vfork, not reap an unregistered child.
(define (registry-sleep-command) : process.ProcessCommand
  (process.command "/usr/bin/sleep" (process.args-single "1")))

(define (assert-registry-exhausted [result : process.ResultProcessChild]) : unit
  (match result
    [(ErrProcessChild error)
      (test.assert-true
        (process.error-spawn-failed? (process.clone-process-error (& error)))
        "registry error is spawn failure")
      (assert-string-owned-eq
        (process.error-message error)
        "process: child capability registry exhausted"
        "registry exhaustion diagnostic")]
    [(OkProcessChild child)
      (with
        ([unexpected child process.cleanup-process-child])
        (io.panic "full registry unexpectedly started child"))]))

(define (run-registry-exhaustion [baseline-fds : i64]) : unit
  (with
    ([a
        (child-or-panic (process.start (registry-sleep-command)) "registry a")
        process.cleanup-process-child]
      [b
        (child-or-panic (process.start (registry-sleep-command)) "registry b")
        process.cleanup-process-child]
      [c
        (child-or-panic (process.start (registry-sleep-command)) "registry c")
        process.cleanup-process-child]
      [d
        (child-or-panic (process.start (registry-sleep-command)) "registry d")
        process.cleanup-process-child])
    (let
      [occupied-fds : i64 (linux-test-open-fd-count process-fd-scan-limit)]
      (process_linux_test_hooks.reset!)
      (assert-registry-exhausted
        (process.start
          (process.command "/usr/bin/sleep" (process.args-single "1"))))
      (let
        [kind : i64 1]
        (while (< kind 16)
          (test.assert-i64-eq
            (process_linux_test_hooks.call-count kind)
            0
            "exhausted start performs no process syscall")
          (set! kind (+ kind 1))))
      (test.assert-i64-eq
        (linux-test-open-fd-count process-fd-scan-limit)
        occupied-fds
        "exhaustion preserves descriptors")
      (assert-output-ok
        (process.wait (&mut b))
        0
        ""
        ""
        "free one registry slot")
      (with
        ([replacement
            (child-or-panic (process.start (true-command)) "registry reuse")
            process.cleanup-process-child])
        (assert-output-ok
          (process.wait (&mut replacement))
          0
          ""
          ""
          "reuse one released slot"))))
  (assert-no-resource-growth baseline-fds "registry exhaustion cleanup"))

;; Workers reserve without spawning, so hooks remain single-threaded. Only
;; atomics coordinate the barrier; the registry's own lock owns slot state.
(define reservation-ready : i64
  0)
(define reservation-release : i64
  0)

(define (reservation-worker) : i64
  (match (unsafe
    (process_runtime.process-runtime-child-reserve))
    [(ProcessRuntimeChildRegistryExhausted)
      (unsafe
        (atomic-fetch-add! (ptr-addr-of reservation-ready) 1))
      1]
    [(ProcessRuntimeChildReserved child)
      (with
        ([reserved child process_runtime.cleanup-process-runtime-child])
        ;; The same token in a fresh box cannot cancel the real reservation.
        (with
          ([copy
              (process_runtime.ProcessRuntimeChild
                (box (deref reserved.authority)))
              process_runtime.cleanup-process-runtime-child])
          unit)
        (unsafe
          (atomic-fetch-add! (ptr-addr-of reservation-ready) 1))
        (while (=
          (unsafe
            (atomic-load (ptr-addr-of reservation-release)))
          0)
          (unsafe
            (syscall 24)
            unit)
          unit)
        42)]))

(define (spawn-reservation-worker) : reservation_thread.Handle
  (match (reservation_thread.spawn
    (lambda () : i64
      (reservation-worker)))
    [(reservation_thread.I64SpawnOk worker) worker]
    [(reservation_thread.I64SpawnErr _)
      (io.panic "reservation worker spawn failed")]))

(define (run-concurrent-reservation-round) : unit
  (unsafe
    (atomic-store! (ptr-addr-of reservation-ready) 0))
  (unsafe
    (atomic-store! (ptr-addr-of reservation-release) 0))
  (let
    [a : reservation_thread.Handle (spawn-reservation-worker)]
    [b : reservation_thread.Handle (spawn-reservation-worker)]
    [c : reservation_thread.Handle (spawn-reservation-worker)]
    [d : reservation_thread.Handle (spawn-reservation-worker)]
    [deadline : i64 (+ (profile.now-ticks) 5000000000)]
    (while (and
      (<
        (unsafe
          (atomic-load (ptr-addr-of reservation-ready)))
        4)
      (< (profile.now-ticks) deadline))
      (unsafe
        (syscall 24)
        unit)
      unit)
    (test.assert-i64-eq
      (unsafe
        (atomic-load (ptr-addr-of reservation-ready)))
      4
      "all reservation workers reached barrier")
    (match (unsafe
      (process_runtime.process-runtime-child-reserve))
      [(ProcessRuntimeChildRegistryExhausted) unit]
      [(ProcessRuntimeChildReserved child)
        (with
          ([unexpected child process_runtime.cleanup-process-runtime-child])
          (io.panic "concurrent reservations did not fill unique slots"))])
    (unsafe
      (atomic-store! (ptr-addr-of reservation-release) 1))
    (test.assert-i64-eq
      (reservation_thread.join-value-or (reservation_thread.join a) -1)
      42
      "reservation worker a")
    (test.assert-i64-eq
      (reservation_thread.join-value-or (reservation_thread.join b) -1)
      42
      "reservation worker b")
    (test.assert-i64-eq
      (reservation_thread.join-value-or (reservation_thread.join c) -1)
      42
      "reservation worker c")
    (test.assert-i64-eq
      (reservation_thread.join-value-or (reservation_thread.join d) -1)
      42
      "reservation worker d")))

(define (run-concurrent-reservation-reuse [baseline-fds : i64]) : unit
  (run-concurrent-reservation-round)
  (run-concurrent-reservation-round)
  (assert-no-resource-growth baseline-fds "concurrent reservation reuse")
  (with
    ([child
        (child-or-panic
          (process.start (true-command))
          "post-reservation native start")
        process.cleanup-process-child])
    (assert-output-ok
      (process.wait (&mut child))
      0
      ""
      ""
      "native start after reservation reuse"))
  (assert-no-resource-growth baseline-fds "post-reservation native cleanup"))

(define (bounded-command [script : String]) : process.ProcessCommand
  (process.command
    "/bin/sh"
    (process.args-cons "-c" (process.args-single script))))

(define (binary-stream [first : u8]) : String
  (let
    [bytes : (__tl_dyn-array u8) (__tl_make-array u8 3)]
    (set! (array-ref bytes 0) first)
    (set! (array-ref bytes 2) (cast 255 : u8))
    (unsafe
      (string-from-bytes (io.array-const-ptr bytes) 3))))

(define (capture-ready? [fd : i64]) : bool
  (let
    [stat : (Array i64 18) (make-array i64 18)]
    (and
      (=
        (unsafe
          (syscall 5 fd (cast (ptr->int (__tl_array-data stat)) : i64)))
        0)
      (= (array-ref stat 6) 3))))

(define (assert-bounded-child-ready) : unit
  (let
    [attempts : i64 0]
    (while (not
      (and
        (capture-ready? (process_linux_test_hooks.last-child-stdout))
        (capture-ready? (process_linux_test_hooks.last-child-stderr))))
      (test.assert-true
        (< attempts 400)
        "child did not write both capture streams")
      (match (time.sleep-ms 10)
        [(time.OkTimeUnit) unit]
        [(time.ErrTimeUnit _) (io.panic "fixture sleep failed")])
      (+= attempts 1))))

(define (assert-bounded-wait-error
  [result : process.ProcessWaitResult]
  [expected : String]) : unit
  (match result
    [(ProcessWaitErr error)
      (assert-string-owned-eq
        (process.error-message error)
        expected
        "bounded wait error")]
    [_ (io.panic "expected bounded wait failure")]))

(define (wait-for-retry-test [child : (&mut process.ProcessChild)] [mode : i64]) : process.ResultProcessOutput
  (cond
    [(= mode 0) (process.wait child)]
    [(= mode 1)
      (match (process.wait-for child 4000)
        [(ProcessWaitReady output) (process.OkProcessOutput output)]
        [(ProcessWaitErr error) (process.ErrProcessOutput error)]
        [_ (io.panic "retry test child did not exit")])]
    [else (process.terminate-and-wait child)]))

(define (run-reap-retries [baseline-fds : i64]) : unit
  (let
    [mode : i64 0]
    (while (< mode 3)
      (process_linux_test_hooks.reset!)
      (with
        ([child
            (child-or-panic
              (process.start
                (bounded-command
                  (if (= mode 2)
                    "printf 'A\\000\\377'; printf 'B\\000\\377' >&2; exec /usr/bin/sleep 15"
                    "printf 'A\\000\\377'; printf 'B\\000\\377' >&2; exit 37")))
              "start reap retry child")
            process.cleanup-process-child])
        (assert-bounded-child-ready)
        (process_linux_test_hooks.fail-on!
          process_runtime.process-linux-syscall-wait-before
          1
          5)
        (assert-output-error
          (wait-for-retry-test (&mut child) mode)
          "process: wait failed"
          "pre-reap failure")
        (process_linux_test_hooks.fail-on!
          process_runtime.process-linux-syscall-wait-status
          2
          (if (= mode 1)
            0xffff
            0x137f))
        (assert-output-error
          (wait-for-retry-test (&mut child) mode)
          "process: wait failed"
          "nonterminal reap status")
        (assert-output-ok
          (wait-for-retry-test (&mut child) mode)
          (if (= mode 2)
            137
            37)
          (binary-stream (cast 65 : u8))
          (binary-stream (cast 66 : u8))
          "reap retry preserves status and captures")
        (assert-output-error
          (wait-for-retry-test (&mut child) mode)
          "process: invalid or consumed child capability"
          "reap retry consumes owner"))
      (assert-no-resource-growth baseline-fds "reap retry cleanup")
      (+= mode 1))))

(define (run-wait-authority-loss [baseline-fds : i64]) : unit
  (let
    [mode : i64 0]
    (while (< mode 3)
      (process_linux_test_hooks.reset!)
      (with
        ([child
            (child-or-panic
              (process.start (true-command))
              "start authority loss child")
            process.cleanup-process-child])
        ;; A separate native waiter consumes the status, so the API sees real ECHILD.
        (let
          [pid : i64 (process_linux_test_hooks.last-child-pid)]
          [result : i64 -4]
          (while (= result -4)
            (set!
              result
              (unsafe
                (syscall 61 pid 0 0 0))))
          (test.assert-i64-eq result pid "external reap"))
        (assert-output-error
          (wait-for-retry-test (&mut child) mode)
          "process: wait failed"
          "ECHILD reports lost authority")
        (assert-no-resource-growth baseline-fds "ECHILD closes captures")
        (assert-output-error
          (wait-for-retry-test (&mut child) mode)
          "process: invalid or consumed child capability"
          "ECHILD consumes owner"))
      (+= mode 1))))

(define (run-bounded-wait [baseline-fds : i64]) : unit
  (process_linux_test_hooks.reset!)
  (with
    ([child
        (child-or-panic
          (process.start
            (bounded-command
              "printf 'A\\000\\377'; printf 'B\\000\\377' >&2; exit 37"))
          "start natural capture")
        process.cleanup-process-child])
    (process_linux_test_hooks.fail-on!
      process_runtime.process-linux-syscall-observe
      1
      4)
    (process_linux_test_hooks.fail-second-on!
      process_runtime.process-linux-syscall-wait
      1
      4)
    (match (process.wait-for (&mut child) 9223372036854775807)
      [(ProcessWaitReady output)
        (test.assert-i64-eq
          (process.output-status output)
          37
          "large wait status")
        (test.assert-string-eq
          (& (process.output-stdout output))
          (& (binary-stream (cast 65 : u8)))
          "large wait stdout")
        (test.assert-string-eq
          (& (process.output-stderr output))
          (& (binary-stream (cast 66 : u8)))
          "large wait stderr")]
      [_ (io.panic "large wait missed completion")])
    (test.assert-i64-eq
      (process_linux_test_hooks.call-count
        process_runtime.process-linux-syscall-wait)
      2
      "interrupted reap retried")
    (assert-bounded-wait-error
      (process.wait-for (&mut child) 0)
      "process: invalid or consumed child capability"))
  (assert-no-resource-growth baseline-fds "bounded natural cleanup")
  (process_linux_test_hooks.reset!)
  (with
    ([child
        (child-or-panic
          (process.start
            (bounded-command
              "printf 'A\\000\\377'; printf 'B\\000\\377' >&2; exec /usr/bin/sleep 15"))
          "start forced capture")
        process.cleanup-process-child])
    (assert-bounded-child-ready)
    (assert-bounded-wait-error
      (process.wait-for (&mut child) -1)
      "process: wait duration must be nonnegative")
    (test.assert-i64-eq
      (process_linux_test_hooks.call-count
        process_runtime.process-linux-syscall-observe)
      0
      "negative wait does not observe")
    (process_linux_test_hooks.fail-on!
      process_runtime.process-linux-syscall-observe
      1
      5)
    (assert-bounded-wait-error
      (process.wait-for (&mut child) 0)
      "process: wait failed")
    (process_linux_test_hooks.fail-on!
      process_runtime.process-linux-syscall-observe-code
      2
      4)
    (match (process.wait-for (&mut child) 0)
      [(ProcessWaitTimeout owner)
        (with
          ([live owner process.cleanup-process-child])
          (test.assert-i64-eq
            (process_linux_test_hooks.call-count
              process_runtime.process-linux-syscall-observe)
            2
            "zero polls once on a synthetic CLD_TRAPPED")
          (test.assert-i64-eq
            (process_linux_test_hooks.call-count
              process_runtime.process-linux-syscall-wait)
            0
            "nonterminal observation does not reap")
          (assert-output-error
            (process.wait (&mut child))
            "process: invalid or consumed child capability"
            "timeout moved owner")
          (match (process.wait-for (&mut live) 20)
            [(ProcessWaitTimeout next)
              (with
                ([remaining next process.cleanup-process-child])
                (process_linux_test_hooks.fail-on!
                  process_runtime.process-linux-syscall-kill
                  1
                  1)
                (assert-output-error
                  (process.terminate-and-wait (&mut remaining))
                  "process: terminate failed (-1)"
                  "failed kill retains owner")
                (process_linux_test_hooks.fail-on!
                  process_runtime.process-linux-syscall-kill
                  2
                  4)
                (assert-output-ok
                  (process.terminate-and-wait (&mut remaining))
                  137
                  (binary-stream (cast 65 : u8))
                  (binary-stream (cast 66 : u8))
                  "kill retries EINTR and retains bytes")
                (assert-output-error
                  (process.terminate-and-wait (&mut remaining))
                  "process: invalid or consumed child capability"
                  "termination consumes owner"))]
            [_ (io.panic "expected finite timeout")]))]
      [_ (io.panic "expected zero timeout")]))
  (test.assert-i64-eq
    (process_linux_test_hooks.call-count
      process_runtime.process-linux-syscall-wait)
    1
    "terminated child reaped once")
  (assert-no-resource-growth baseline-fds "bounded forced cleanup")
  (process_linux_test_hooks.reset!)
  (with
    ([child
        (child-or-panic
          (process.start (registry-sleep-command))
          "start dropped timeout")
        process.cleanup-process-child]
      [result
        (process.wait-for (&mut child) 0)
        process.cleanup-process-wait-result])
    (match (& result)
      [(ProcessWaitTimeout _) unit]
      [_ (io.panic "expected timeout to own child on drop")]))
  (assert-no-resource-growth baseline-fds "timeout result drop cleanup")
  (cfg
    (not windows)
    (begin
      (process_linux_test_hooks.reset!)
      (with
        ([child
            (child-or-panic
              (process.start (bounded-command "exit 39"))
              "start natural termination")
            process.cleanup-process-child])
        (let
          [pid : i64 (process_linux_test_hooks.last-child-pid)]
          [attempts : i64 0]
          (while (=
            (unsafe
              (process_runtime.linux-observe-child pid 0))
            0)
            (test.assert-true (< attempts 400) "child did not exit")
            (match (time.sleep-ms 10)
              [(time.OkTimeUnit) unit]
              [(time.ErrTimeUnit _) (io.panic "fixture sleep failed")])
            (+= attempts 1))
          (test.assert-i64-eq
            (unsafe
              (process_runtime.linux-observe-child pid 0))
            1
            "exited leader remains waitable")
          (assert-output-ok
            (process.terminate-and-wait (&mut child))
            39
            ""
            ""
            "termination preserves natural status")
          (test.assert-i64-eq
            (process_linux_test_hooks.call-count
              process_runtime.process-linux-syscall-kill)
            0
            "completed leader is never signaled")))
      (assert-no-resource-growth baseline-fds "natural termination cleanup"))
    unit)
  (let
    [round : i64 0]
    (while (< round 24)
      (with
        ([child
            (child-or-panic
              (process.start (registry-sleep-command))
              "start kill stress")
            process.cleanup-process-child])
        (assert-output-ok
          (process.terminate-and-wait (&mut child))
          137
          ""
          ""
          "kill stress")
        (assert-no-resource-growth baseline-fds "termination stress cleanup"))
      (+= round 1))))

;; Sealed launch image faults. Every failure releases its descriptors, and a
;; sealed launch passes the child no descriptor beyond a contained path
;; launch's (both close inherited foreign descriptors).
(define (image-capture-limits) : process.ProcessCaptureLimits
  (match (process.capture-limits 65536 65536 (process.FailAndTerminate))
    [(OkProcessCaptureLimits limits) limits]
    [(ErrProcessCaptureLimits _) (io.panic "image capture limits")]))

;: Run `command` from `image` and return its stdout, or a failure marker.
(define (image-run-stdout
  [image : (& process.ProcessSealedImage)]
  [command : process.ProcessCommand]) : String
  (match (process.start-bounded-image command image (& (image-capture-limits)))
    [(ErrProcessChild _) "<spawn-failed>"]
    [(OkProcessChild started)
      (with
        ([child started process.cleanup-process-child])
        (match (process.wait-for-capture (&mut child) 10000)
          [(ProcessCaptureReady output)
            (if (= output.status 0)
              (byte_buf.to-string output.stdout.bytes)
              "<nonzero-status>")]
          [(ProcessCaptureOutputLimit _) "<output-limit>"]
          [(ProcessCaptureTimeout live)
            (with ([_late live process.cleanup-process-child]) "<timeout>")]
          [(ProcessCaptureWaitErr _) "<wait-failed>"]))]))

;: Seal `path`; a sealed image must also launch `/usr/bin/true` cleanly.
(define (image-outcome [path : (& str)]) : String
  (match (process.seal-image path 268435456)
    [(OkProcessSealedImage image)
      (let
        [stdout : String (image-run-stdout (& image) (true-command))]
        (process.cleanup-process-sealed-image image)
        (if (string.eq (& stdout) "")
          "ok"
          stdout))]
    [(ErrProcessSealedImage failure)
      (match failure
        [(ProcessImageUnsupported _) "unsupported"]
        [(ProcessImageTooLarge) "too-large"]
        [(ProcessImageShortCopy) "short-copy"]
        [(ProcessImageSealFailed _) "seal-failed"]
        [(ProcessImageScript) "script"]
        [(ProcessImageIo _) "io"])]))

(define (assert-image-fault
  [kind : i64]
  [call : i64]
  [errno-code : i64]
  [path : (& str)]
  [expected : (& str)]
  [baseline-fds : i64]
  [label : String]) : unit
  (process_linux_test_hooks.reset!)
  (process_linux_test_hooks.fail-on! kind call errno-code)
  (test.assert-string-eq
    (& (image-outcome path))
    expected
    (string.copy (& label)))
  (process_linux_test_hooks.reset!)
  (assert-no-resource-growth baseline-fds (string.copy (& label)))
  (test.assert-string-eq
    (& (image-outcome "/usr/bin/true"))
    "ok"
    (str_cat.str-cat (& label) " follow-up")))

(define (run-image-faults [baseline-fds : i64]) : unit
  (assert-image-fault
    process_runtime.process-linux-syscall-memfd
    1
    13
    "/usr/bin/true"
    "unsupported"
    baseline-fds
    "image memfd rejected by a no-exec policy")
  (assert-image-fault
    process_runtime.process-linux-syscall-memfd
    1
    22
    "/usr/bin/true"
    "ok"
    baseline-fds
    "image memfd without MFD_EXEC support")
  ;; The second chunk reads as end of file: fewer bytes than the opened length.
  (assert-image-fault
    process_runtime.process-linux-syscall-image-read
    2
    0
    "/usr/bin/bash"
    "short-copy"
    baseline-fds
    "image short copy")
  (assert-image-fault
    process_runtime.process-linux-syscall-image-read
    1
    5
    "/usr/bin/true"
    "io"
    baseline-fds
    "image source read failure")
  (assert-image-fault
    process_runtime.process-linux-syscall-image-seal-add
    1
    1
    "/usr/bin/true"
    "seal-failed"
    baseline-fds
    "image seal add failure")
  ;; Verification reads back no seals at all.
  (assert-image-fault
    process_runtime.process-linux-syscall-image-seal-verify
    1
    0
    "/usr/bin/true"
    "seal-failed"
    baseline-fds
    "image seal mismatch")
  (process_linux_test_hooks.reset!)
  (match (process.seal-image "/usr/bin/true" 268435456)
    [(ErrProcessSealedImage _) (io.panic "image for exec fault")]
    [(OkProcessSealedImage image)
      (process_linux_test_hooks.child-fail-on!
        process_runtime.process-linux-child-syscall-exec
        2)
      (test.assert-string-eq
        (& (image-run-stdout (& image) (true-command)))
        "<spawn-failed>"
        "image execveat failure")
      (process_linux_test_hooks.reset!)
      ;; CLOEXEC closes the image descriptor at exec: the child sees exactly
      ;; the descriptors of a path launch.
      (match (process.seal-image "/usr/bin/ls" 268435456)
        [(ErrProcessSealedImage _) (io.panic "image for descriptor proof")]
        [(OkProcessSealedImage ls)
          (let
            [sealed : String
              (image-run-stdout
                (& ls)
                (process.command
                  "/usr/bin/ls"
                  (process.args-single "/proc/self/fd")))]
            ;; The same contained launch by path: only the image differs.
            [by-path : String
              (match (process.start-bounded
                (process.command
                  "/usr/bin/ls"
                  (process.args-single "/proc/self/fd"))
                (& (image-capture-limits)))
                [(ErrProcessChild _) "<path-launch-failed>"]
                [(OkProcessChild started)
                  (with
                    ([child started process.cleanup-process-child])
                    (match (process.wait-for-capture (&mut child) 10000)
                      [(ProcessCaptureReady output)
                        (byte_buf.to-string output.stdout.bytes)]
                      [(ProcessCaptureOutputLimit _) "<output-limit>"]
                      [(ProcessCaptureTimeout live)
                        (with
                          ([_late live process.cleanup-process-child])
                          "<timeout>")]
                      [(ProcessCaptureWaitErr _) "<wait-failed>"]))])]
            (process.cleanup-process-sealed-image ls)
            (test.assert-string-eq
              (& sealed)
              (& by-path)
              "image descriptor leak")
            (test.assert-string-eq
              (& sealed)
              "0\n1\n2\n3\n"
              "image child descriptors"))])
      (process.cleanup-process-sealed-image image)])
  (assert-no-resource-growth baseline-fds "image faults"))

(define (fault-main) : i64
  (let
    [baseline-fds : i64 (linux-test-open-fd-count process-fd-scan-limit)]
    (test.assert-true (linux-test-no-children?) "initial child state")
    (run-parent-faults baseline-fds)
    (run-sigpipe-faults baseline-fds)
    (run-standard-fd-collisions baseline-fds)
    (run-child-faults baseline-fds)
    (run-exec-channel-faults baseline-fds)
    (run-capture-faults baseline-fds)
    (run-async-and-inherited-faults baseline-fds)
    (run-child-capability-safety baseline-fds)
    (run-registry-exhaustion baseline-fds)
    (run-concurrent-reservation-reuse baseline-fds)
    (run-bounded-wait baseline-fds)
    (run-reap-retries baseline-fds)
    (run-wait-authority-loss baseline-fds)
    (run-stress 20 baseline-fds)
    (run-metrics baseline-fds)
    (run-image-faults baseline-fds)
    42))

;; Run without process-linux-test-hooks: its fault counters are intentionally
;; single-threaded, whereas this exercises native publication and claiming.
(define (native-child-worker) : i64
  (let
    [iteration : i64 0]
    (while (< iteration 32)
      (match (process.start (missing-command))
        [(ErrProcessChild error)
          (unless
            (process.error-spawn-failed? error)
            (io.panic "concurrent failed exec returns spawn error"))]
        [(OkProcessChild child)
          (with
            ([unexpected child process.cleanup-process-child])
            (io.panic "missing concurrent executable started"))])
      (with
        ([child
            (child-or-panic (process.start (true-command)) "concurrent start")
            process.cleanup-process-child])
        ;; Harness assertion mutates unsynchronized `stdlib.runtime/runtime-test-case-failed`.
        (unsafe
          (assert-output-ok
            (process.wait (&mut child))
            0
            ""
            ""
            "concurrent wait")))
      (set! iteration (+ iteration 1)))
    42))

(define (spawn-native-child-worker) : reservation_thread.Handle
  (match (reservation_thread.spawn
    (lambda () : i64
      (native-child-worker)))
    [(reservation_thread.I64SpawnOk worker) worker]
    [(reservation_thread.I64SpawnErr _)
      (io.panic "native child worker spawn failed")]))

;; Overlapping stdin writers (#7646). Each child holds its stdin pipe unread
;; until the go file exists, so both writers block in write(2) on a full pipe.
;; The main thread creates the file only after /proc shows both writer threads
;; inside write(2); the children then exit and both writes fail with EPIPE.
(define sigpipe-go-file : String
  "process-sigpipe-go")
(define sigpipe-writer-a : i64
  0)
(define sigpipe-writer-b : i64
  0)

(define (sigpipe-held-command) : process.ProcessCommand
  (process.command-with-stdin
    (bounded-command
      "i=0; while [ ! -e process-sigpipe-go ] && [ $i -lt 3000 ]; do sleep 0.01; i=$((i+1)); done")
    (large-stdin)))

;; True when thread `tid` of this process is blocked in write(2): its
;; /proc syscall line starts with the syscall number 1.
(define (thread-in-write? [tid : i64]) : bool
  (let
    [path : (__tl_dyn-array u8)
      (io.c-string
        (&
          (string.concat3
            "/proc/self/task/"
            (string.int->string tid)
            "/syscall")))]
    [line : (__tl_dyn-array u8) (__tl_make-array u8 2)]
    [fd : i64
      (unsafe
        (syscall 2 (process_runtime.array-u8-addr (& path)) 524288 0))]
    (if (< fd 0)
      false
      (let
        [count : i64
          (unsafe
            (syscall 0 fd (process_runtime.array-u8-addr (& line)) 2))]
        (test.assert-i64-eq
          (unsafe
            (syscall 3 fd))
          0
          "close task syscall file")
        (and
          (= count 2)
          (= (array-ref line 0) (cast 49 : u8))
          (= (array-ref line 1) (cast 32 : u8)))))))

(define (sigpipe-writer-tid [first? : bool]) : i64
  (unsafe
    (if first?
      (atomic-load (ptr-addr-of sigpipe-writer-a))
      (atomic-load (ptr-addr-of sigpipe-writer-b)))))

;; The first writer blocks SIGPIPE and raises one before its call, which the
;; runtime must leave pending; the second keeps SIGPIPE unblocked with the
;; default disposition, so a leaked SIGPIPE kills the fixture.
(define (sigpipe-writer [first? : bool]) : i64
  (let
    ;; Harness helper calls `test.assert-*` (unsynchronized `runtime-test-case-failed`).
    [mask : u64
      (unsafe
        (thread-signal-mask))]
    [prior : u64
      (if first?
        ;; Harness helper calls `test.assert-*` (unsynchronized `runtime-test-case-failed`).
        (unsafe
          (raise-blocked-sigpipe!))
        mask)]
    [tid : i64
      (unsafe
        (syscall 186))]
    (unsafe
      (if first?
        (atomic-store! (ptr-addr-of sigpipe-writer-a) tid)
        (atomic-store! (ptr-addr-of sigpipe-writer-b) tid)))
    ;; Harness assertions mutate unsynchronized `stdlib.runtime/runtime-test-case-failed`.
    (unsafe
      (assert-output-ok
        (process.output (sigpipe-held-command))
        0
        ""
        ""
        "overlapping EPIPE writer returns"))
    (if first?
      (unsafe
        (test.assert-true
          (sigpipe-pending?)
          "overlap keeps pre-pending SIGPIPE")
        (test.assert-true
          (= (thread-signal-mask) (bit-or prior sigpipe-bit))
          "overlap restores the blocked mask exactly")
        (discard-blocked-sigpipe! prior))
      (unsafe
        (test.assert-true (not (sigpipe-pending?)) "overlap leaks no SIGPIPE")))
    (unsafe
      (test.assert-true (= (thread-signal-mask) mask) "overlap writer mask"))
    42))

(define (spawn-sigpipe-writer [first? : bool]) : reservation_thread.Handle
  (match (if first?
    (reservation_thread.spawn
      (lambda () : i64
        (sigpipe-writer true)))
    (reservation_thread.spawn
      (lambda () : i64
        (sigpipe-writer false))))
    [(reservation_thread.I64SpawnOk worker) worker]
    [(reservation_thread.I64SpawnErr _)
      (io.panic "SIGPIPE writer spawn failed")]))

(define (go-file-path) : (__tl_dyn-array u8)
  (io.c-string (& sigpipe-go-file)))

(define (run-overlapping-sigpipe-writers [baseline-fds : i64]) : unit
  (let
    [mask : u64 (thread-signal-mask)]
    [disposition : u64 (sigpipe-disposition)]
    [go : (__tl_dyn-array u8) (go-file-path)]
    [polls : i64 0]
    (unsafe
      (syscall 87 (process_runtime.array-u8-addr (& go))))
    (unsafe
      (atomic-store! (ptr-addr-of sigpipe-writer-a) 0))
    (unsafe
      (atomic-store! (ptr-addr-of sigpipe-writer-b) 0))
    (let
      [a : reservation_thread.Handle (spawn-sigpipe-writer true)]
      [b : reservation_thread.Handle (spawn-sigpipe-writer false)]
      (while (not
        (and
          (!= (sigpipe-writer-tid true) 0)
          (!= (sigpipe-writer-tid false) 0)
          (thread-in-write? (sigpipe-writer-tid true))
          (thread-in-write? (sigpipe-writer-tid false))))
        (when (= polls 10000) (io.panic "SIGPIPE writers never overlapped"))
        (match (time.sleep-ms 1)
          [(time.OkTimeUnit) unit]
          [(time.ErrTimeUnit _) (io.panic "fixture sleep failed")])
        (+= polls 1))
      (let
        [created : i64
          (unsafe
            (syscall 2 (process_runtime.array-u8-addr (& go)) 524865 384))]
        (test.assert-true (>= created 0) "create go file")
        (test.assert-i64-eq
          (unsafe
            (syscall 3 created))
          0
          "close go file"))
      (test.assert-i64-eq
        (reservation_thread.join-value-or (reservation_thread.join a) -1)
        42
        "SIGPIPE writer a")
      (test.assert-i64-eq
        (reservation_thread.join-value-or (reservation_thread.join b) -1)
        42
        "SIGPIPE writer b"))
    (test.assert-i64-eq
      (unsafe
        (syscall 87 (process_runtime.array-u8-addr (& go))))
      0
      "remove go file")
    (assert-signal-state mask disposition "overlapping writers signal state")
    (assert-output-ok
      (process.output (true-command))
      0
      ""
      ""
      "clean call after overlapping writers")
    (assert-no-resource-growth baseline-fds "overlapping writers cleanup")))

(define (native-concurrency-main) : i64
  (let
    [baseline-fds : i64 (linux-test-open-fd-count process-fd-scan-limit)]
    [a : reservation_thread.Handle (spawn-native-child-worker)]
    [b : reservation_thread.Handle (spawn-native-child-worker)]
    [c : reservation_thread.Handle (spawn-native-child-worker)]
    [d : reservation_thread.Handle (spawn-native-child-worker)]
    (test.assert-i64-eq
      (reservation_thread.join-value-or (reservation_thread.join a) -1)
      42
      "native worker a")
    (test.assert-i64-eq
      (reservation_thread.join-value-or (reservation_thread.join b) -1)
      42
      "native worker b")
    (test.assert-i64-eq
      (reservation_thread.join-value-or (reservation_thread.join c) -1)
      42
      "native worker c")
    (test.assert-i64-eq
      (reservation_thread.join-value-or (reservation_thread.join d) -1)
      42
      "native worker d")
    (assert-no-resource-growth baseline-fds "concurrent native child cleanup")
    (run-overlapping-sigpipe-writers baseline-fds)
    (io.println
      "process-linux-concurrency workers=4 starts=128 failed-execs=128 sigpipe-writers=2 zombies=0")
    42))

(define (main) : i64
  (cfg process-child-concurrency-test (native-concurrency-main) (fault-main)))