(import stdlib.io)
(import stdlib.process)
(cfg process-windows-test-hooks (import stdlib.process_runtime))
(import stdlib.string)
(import stdlib.test)

(unsafe
  (extern (read-file
    [handle : i64]
    [data : (MutPtr u8)]
    [size : i32]
    [received : (MutPtr i32)]
    [overlapped : i64]) : i32 (:symbol "ReadFile")))

(unsafe
  (extern (get-std-handle [stream : i32]) : i64 (:symbol "GetStdHandle")))

(unsafe
  (extern (set-std-handle [stream : i32] [handle : i64]) : i32 (:symbol "SetStdHandle")))

(unsafe
  (extern (create-pipe
    [reader : (MutPtr i64)]
    [writer : (MutPtr i64)]
    [security : i64]
    [size : i32]) : i32 (:symbol "CreatePipe")))

(unsafe
  (extern (close-handle [handle : i64]) : i32 (:symbol "CloseHandle")))

(unsafe
  (extern (get-last-error) : i32 (:symbol "GetLastError")))

(unsafe
  (extern (get-current-process) : i64 (:symbol "GetCurrentProcess")))

(unsafe
  (extern (get-handle-count [process : i64] [count : (MutPtr i32)]) : i32 (:symbol "GetProcessHandleCount")))

(unsafe
  (extern (create-event
    [attributes : (MutPtr u64)]
    [manual : i32]
    [initial : i32]
    [name : i64]) : i64 (:symbol "CreateEventA")))

(unsafe
  (extern (set-event [handle : i64]) : i32 (:symbol "SetEvent")))

(unsafe
  (extern (wait-single [handle : i64] [milliseconds : i32]) : i32 (:symbol "WaitForSingleObject")))

(define payload-size : i64
  135173)

(define (input-byte [index : i64]) : u8
  (cast (% index 251) : u8))

(define (payload) : String
  (let
    [bytes : (__tl_dyn-array u8) (__tl_make-array u8 payload-size)]
    [index : i64 0]
    (while (< index payload-size)
      (set! (array-ref bytes index) (input-byte index))
      (set! index (+ index 1)))
    (unsafe
      (string-from-bytes (io.array-const-ptr bytes) payload-size))))

(unsafe
  (define (verify-input [expected : i64]) : unit
    (unsafe
      (let
        [handle : i64 (get-std-handle -10)]
        [bytes : (Array u8 4096) (make-array u8 4096)]
        [received : (Array i32 1) (make-array i32 1)]
        [index : i64 0]
        (while true
          (let
            [ok : i32
              (read-file
                handle
                (__tl_array-data bytes)
                4096
                (__tl_array-data received)
                0)]
            (when
              (= ok 0)
              (test.assert-i64-eq (cast (get-last-error) : i64) 109 "pipe EOF")
              (break))
            (let
              [count : i64 (cast (array-ref received 0) : i64)]
              [offset : i64 0]
              (when (= count 0) (break))
              (while (< offset count)
                (test.assert-true
                  (= (array-ref bytes offset) (input-byte index))
                  "exact binary stdin")
                (set! index (+ index 1))
                (set! offset (+ offset 1))))))
        (test.assert-i64-eq index expected "stdin length")))))

(define (child [mode : String]) : i64
  (cond
    [(string.eq (& mode) "capture")
      (unsafe
        (verify-input payload-size))
      (io.print "stdout")
      (io.eprint "stderr")
      3221225477]
    [(string.eq (& mode) "inherit")
      (unsafe
        (verify-input payload-size))
      7]
    [(string.eq (& mode) "empty")
      (unsafe
        (verify-input 0))
      8]
    [(string.eq (& mode) "ambient")
      (unsafe
        (verify-input 1))
      9]
    [(string.eq (& mode) "early")
      (unsafe
        (test.assert-true
          (!= (close-handle (get-std-handle -10)) 0)
          "child closes stdin"))
      10]
    [(string.eq (& mode) "sentinel")
      (let
        [num : String (io.arg 2)]
        (unsafe
          (set-event (string.>int (& num)))))
      11]
    [else
      (io.print "stdout")
      (io.eprint "stderr")
      12]))

(define (command [mode : String]) : process.ProcessCommand
  (process.command (io.arg 0) (process.args-single mode)))

(define (expect
  [result : process.ResultProcessOutput]
  [status : i64]
  [stdout : String]
  [stderr : String]) : unit
  (match result
    [(OkProcessOutput output)
      (test.assert-i64-eq (process.output-status output) status "child status")
      (let
        [actual-out : String (process.output-stdout output)]
        [actual-err : String (process.output-stderr output)]
        (test.assert-string-eq (& actual-out) (& stdout) "child stdout")
        (test.assert-string-eq (& actual-err) (& stderr) "child stderr"))]
    [(ErrProcessOutput error) (io.panic (process.error-message error))]))

(define (success) : unit
  (expect (process.output (command "simple")) 12 "stdout" "stderr"))

(unsafe
  (define (handle-count) : i64
    (unsafe
      (let
        [count : (Array i32 1) (make-array i32 1)]
        (test.assert-true
          (!=
            (get-handle-count (get-current-process) (__tl_array-data count))
            0)
          "GetProcessHandleCount")
        (cast (array-ref count 0) : i64)))))

(unsafe
  (define (assert-allowlist) : unit
    (unsafe
      (let
        [security : (Array u64 3)
          (array (cast 24 : u64) (cast 0 : u64) (cast 1 : u64))]
        [sentinel : i64 (create-event (__tl_array-data security) 1 0 0)]
        (test.assert-true (!= sentinel 0) "create inheritable event")
        (expect
          (process.output
            (process.command-with-arg
              (command "sentinel")
              (string.int->string sentinel)))
          11
          ""
          "")
        (test.assert-i64-eq
          (cast (wait-single sentinel 0) : i64)
          258
          "unrelated event was not inherited")
        (test.assert-true (!= (close-handle sentinel) 0) "close sentinel")))))

(unsafe
  (define (assert-ambient-stdin) : unit
    (unsafe
      (let
        [previous : i64 (get-std-handle -10)]
        [handles : (Array i64 2) (make-array i64 2)]
        [pipe : (MutPtr i64) (__tl_array-data handles)]
        (test.assert-true
          (!= (create-pipe pipe (ptr-offset pipe 1) 0 0) 0)
          "create caller stdin")
        (let
          [reader : i64 (array-ref handles 0)]
          [writer : i64 (array-ref handles 1)]
          [bytes : (Array u8 1) (array (cast 0 : u8))]
          [written : (Array i32 1) (make-array i32 1)]
          (test.assert-true
            (!=
              (io.io-win-write-file
                writer
                (ptr-cast (__tl_array-data bytes) : (Ptr u8))
                1
                (__tl_array-data written)
                0)
              0)
            "seed caller stdin")
          (test.assert-true (!= (close-handle writer) 0) "close caller writer")
          (test.assert-true
            (!= (set-std-handle -10 reader) 0)
            "install caller stdin")
          (expect (process.output (command "ambient")) 9 "" "")
          (test.assert-i64-eq
            (get-std-handle -10)
            reader
            "caller still owns its stdin")
          (test.assert-true
            (!= (set-std-handle -10 previous) 0)
            "restore caller stdin")
          (test.assert-true (!= (close-handle reader) 0) "close caller reader"))))))

(cfg
  process-windows-test-hooks
  (define (fault
    [op : i64]
    [hit : i64]
    [cleanup : i64]
    [spawn? : bool]
    [message : String]) : unit
    (let
      [before : i64
        (unsafe
          (handle-count))]
      (process_runtime.windows-test-arm op hit cleanup)
      (match (process.output
        (if (or (= op 1) (= op 2))
          (command "simple")
          (process.command-with-env
            (process.command-with-stdin (command "simple") "payload")
            "TYPELISP_PROCESS_FIXTURE"
            "present")))
        [(OkProcessOutput _)
          (io.panic "injected Win32 failure reported success")]
        [(ErrProcessOutput error)
          (test.assert-true
            (=
              (process.error-spawn-failed?
                (process.clone-process-error (& error)))
              spawn?)
            "primary error category")
          (let
            [actual : String (process.error-message error)]
            (test.assert-string-eq
              (& actual)
              (& message)
              "primary and cleanup error"))])
      (test.assert-i64-eq
        process_runtime.windows-test-operation
        0
        "primary injection consumed")
      (test.assert-i64-eq
        process_runtime.windows-test-cleanup-operation
        0
        "cleanup injection consumed")
      (success)
      (success)
      (test.assert-i64-eq
        (unsafe
          (handle-count))
        before
        "handles after failure and recovery"))))

(cfg
  process-windows-test-hooks
  (define (faults) : unit
    (fault 1 1 0 true "process: GetStdHandle failed (1234)")
    ;; Duplicate a known valid caller stream, even on headless Windows runners.
    (unsafe
      (let
        [previous : i64 (get-std-handle -10)]
        [handles : (Array i64 2) (make-array i64 2)]
        [pipe : (MutPtr i64) (__tl_array-data handles)]
        (test.assert-true
          (!= (create-pipe pipe (ptr-offset pipe 1) 0 0) 0)
          "create duplication fixture")
        (test.assert-true
          (!= (set-std-handle -10 (array-ref handles 0)) 0)
          "install duplication fixture")
        (fault 2 1 0 true "process: DuplicateHandle failed (1234)")
        (test.assert-true (!= (set-std-handle -10 previous) 0) "restore stdin")
        (test.assert-true
          (!= (close-handle (array-ref handles 0)) 0)
          "close duplication reader")
        (test.assert-true
          (!= (close-handle (array-ref handles 1)) 0)
          "close duplication writer")))
    (fault 3 1 0 true "process: CreatePipe failed (1234)")
    (fault
      4
      1
      0
      true
      "process: SetHandleInformation(stdin reader) failed (1234)")
    (fault 5 1 0 true "process: GetTempPathA failed (1234)")
    (fault 6 1 0 true "process: GetTempPathA required length failed (320)")
    (fault 7 2 0 true "process: GetTempFileNameA failed (1234)")
    (fault
      8
      2
      9
      true
      "process: CreateFileA(capture) failed (1234); cleanup: DeleteFileA failed (1235)")
    (fault 10 1 0 true "process: GetEnvironmentStringsA failed (1234)")
    (fault 11 1 0 false "process: FreeEnvironmentStringsA failed (1234)")
    (fault
      12
      1
      0
      true
      "process: InitializeProcThreadAttributeList(size) failed (1234)")
    (fault
      13
      1
      0
      true
      "process: InitializeProcThreadAttributeList failed (1234)")
    (fault 14 1 0 true "process: UpdateProcThreadAttribute failed (1234)")
    (fault
      15
      1
      24
      true
      "process: CreateProcessA failed (1234); cleanup: CloseHandle(stdin reader) failed (1235)")
    (fault 16 1 0 false "process: WriteFile(stdin) failed (1234)")
    (fault 17 1 0 false "process: WaitForSingleObject failed (1234)")
    (fault
      18
      1
      0
      false
      "process: WaitForSingleObject unexpected result failed (258)")
    (fault
      19
      1
      24
      false
      "process: GetExitCodeProcess failed (1234); cleanup: CloseHandle(thread) failed (1235)")
    (fault 20 1 0 false "process: SetFilePointerEx(end) failed (1234)")
    (fault 21 1 0 false "process: SetFilePointerEx(begin) failed (1234)")
    (fault 22 2 0 false "process: ReadFile(stderr) failed (1234)")
    (fault 23 1 0 false "process: ReadFile(capture progress) failed (0)")
    (fault 24 1 0 false "process: CloseHandle(thread) failed (1234)")
    (fault
      26
      1
      11
      true
      "process: environment snapshot terminator failed (13); cleanup: FreeEnvironmentStringsA failed (1235)")
    (fault
      27
      1
      0
      true
      "process: environment snapshot length or terminator failed (203)")))

(define (main) : i64
  (when (> (io.arg-count) 1) (return (child (io.arg 1))))
  (success)
  ;; The first Win32 CreatePipe retains a process-wide handle after both ends
  ;; close. Exercise supplied stdin once before measuring all spawn paths.
  (expect
    (process.output (process.command-with-stdin (command "empty") ""))
    8
    ""
    "")
  (let
    [before : i64
      (unsafe
        (handle-count))]
    (expect
      (process.output
        (process.command-with-stdin (command "capture") (payload)))
      3221225477
      "stdout"
      "stderr")
    (expect
      (process.inherit
        (process.command-with-stdin (command "inherit") (payload)))
      7
      ""
      "")
    (expect
      (process.output (process.command-with-stdin (command "empty") ""))
      8
      ""
      "")
    (expect
      (process.inherit (process.command-with-stdin (command "empty") ""))
      8
      ""
      "")
    (expect
      (process.output (process.command-with-stdin (command "early") (payload)))
      10
      ""
      "")
    (unsafe
      (assert-ambient-stdin))
    (unsafe
      (assert-allowlist))
    (cfg
      process-windows-test-hooks
      (begin
        (faults)
        (process_runtime.windows-test-arm 25 1 0)
        (expect
          (process.output
            (process.command-with-stdin (command "capture") (payload)))
          3221225477
          "stdout"
          "stderr")
        (test.assert-i64-eq
          process_runtime.windows-test-operation
          0
          "short write injection consumed"))
      unit)
    (let
      [jobs : i64 0]
      (while (< jobs 32)
        (success)
        (set! jobs (+ jobs 1))))
    (test.assert-i64-eq
      (unsafe
        (handle-count))
      before
      "handle count after repeated spawns"))
  42)