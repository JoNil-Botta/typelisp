(import build_cli_core as build)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.process_runtime as win)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.test)

(extern (alloc-console) : i32 (:symbol "AllocConsole"))
(extern (free-console) : i32 (:symbol "FreeConsole"))
(extern (send-control-event [event : u32] [group : u32]) : i32 (:symbol "GenerateConsoleCtrlEvent"))

(unsafe
  (extern (create-event
    [attributes : i64]
    [manual : i32]
    [initial : i32]
    [name : (Ptr u8)]) : i64 (:symbol "CreateEventA")))

(extern (set-event [event : i64]) : i32 (:symbol "SetEvent"))

(unsafe
  (extern (wait-for-handles
    [count : u32]
    [handles : (Ptr i64)]
    [all : i32]
    [milliseconds : u32]) : u32 (:symbol "WaitForMultipleObjects")))

(unsafe
  (extern (create-process
    [application : i64]
    [command : (MutPtr u16)]
    [process-attributes : i64]
    [thread-attributes : i64]
    [inherit : i32]
    [flags : i32]
    [environment : i64]
    [directory : i64]
    [startup : (MutPtr u64)]
    [info : (MutPtr u64)]) : i32 (:symbol "CreateProcessW")))

(define detached-process : i32
  0x8)
(define new-process-group : i32
  0x200)
(define ctrl-break-event : u32
  1)
(define child-timeout-ms : i32
  90000)
(define ready-event : i64
  0)
(define registration : i64
  0)

(unsafe
  (define (open-ready-event [name : (& str)]) : i64
    (unsafe
      (let
        [bytes (io.c-string name)]
        [handle (create-event 0 1 0 (io.array-const-ptr bytes))]
        (test.assert-true (!= handle 0) "open archive fixture ready event")
        handle))))

;; The parent sends Ctrl+Break only after readiness. The child's main thread
;; waits for the production control handler to record it before proceeding.
(define (await-cancellation!) : unit
  (test.assert-true
    (!= (set-event ready-event) 0)
    "signal archive fixture ready")
  (let
    [attempt : i64 0]
    (while (and
      (< attempt 3000)
      (not (build.build-package-publication-cancelled? registration)))
      (unsafe
        (win.win-sleep 10))
      (+= attempt 1))
    (test.assert-true
      (build.build-package-publication-cancelled? registration)
      "production publication handler did not record Ctrl+Break")))

(define (rename-before-commit [from : (& str)] [to : (& str)]) : io.ResultIoUnit
  (match (fs.try-rename from to)
    [(OkIoUnit)
      (let
        [name (fs.basename from)]
        (when (string.eq (& name) "f") (await-cancellation!))
        (OkIoUnit))]
    [(ErrIoUnit error) (ErrIoUnit error)]))

(define (run-publication
  [mode : (& str)]
  [root : (& str)]
  [event-name : (& str)]) : i64
  (let
    [dir (fs.path-join root ".t1")]
    [stage
      (build.BuildPackageStagePaths
        (string.copy (& dir))
        (fs.path-join (& dir) "a")
        (fs.path-join (& dir) "o")
        (fs.path-join (& dir) "r")
        (fs.path-join (& dir) "f")
        (fs.path-join (& dir) "i")
        (fs.path-join (& dir) "t"))]
    [plan
      (build.build-package-commit-plan-add
        (build.build-package-commit-plan-add-tlci
          (build.build-package-commit-plan-add
            (build.build-package-commit-plan-add
              (build.build-package-commit-plan-add
                (build.build-package-commit-plan-new)
                (fs.path-join root "archive_cancel.s")
                (string.copy (& stage.asm)))
              (fs.path-join root "archive_cancel.tli")
              (string.copy (& stage.tli)))
            (fs.path-join root "archive_cancel.lib")
            (string.copy (& stage.artifact)))
          (& (fs.path-join root "archive_cancel.tlci"))
          (& stage.tlci)
          false
          false)
        (fs.path-join root "archive_cancel.lib.runtime-inputs")
        (string.copy (& stage.fingerprint)))]
    [rollback? (string.eq mode "rollback")]
    (set!
      ready-event
      (unsafe
        (open-ready-event event-name)))
    (set! registration (build.build-package-publication-cancel-enter))
    (test.assert-true (> registration 0) "register production console handler")
    (match (build.build-package-commit-plan-run-checked
      plan
      (if rollback?
        rename-before-commit
        fs.try-rename)
      registration)
      [(Ok)
        (test.assert-true
          (not rollback?)
          "Ctrl+Break must roll back before commit")
        (await-cancellation!)
        (test.assert-i64-eq
          (build.build-package-clean-stage-checked stage)
          0
          "committed stage cleanup")]
      [(Err message rollback)
        (unless rollback? (io.panic (& message)))
        (test.assert-string-eq
          (& message)
          "build: package archive publication cancelled"
          "archive transaction result")
        (test.assert-i64-eq rollback.len 5 "all prior archive outputs restored")
        (test.assert-string-eq (& rollback.errors) "" "archive rollback errors")
        (build.build-package-clean-stage-after-rollback (& stage) rollback)])
    (let
      [status (build.build-package-publication-cancel-leave registration)]
      (test.assert-i64-eq
        status
        130
        "production handler cleanup reports cancellation")
      (test.assert-true
        (not (build.build-package-publication-cancelled? registration))
        "production handler cleanup retires cancellation state")
      (unsafe
        (win.win-close-handle ready-event))
      status)))

(unsafe
  (define (wide-command [command : (& win.ProcessRuntimeCommand)]) : (__tl_dyn-array
      u16)
    (unsafe
      (let
        [bytes (io.c-string (& (win.windows-cmdline command)))]
        [capacity (cast (array-length bytes) : i32)]
        [wide (__tl_make-array u16 (cast capacity : i64))]
        (test.assert-true
          (>
            (fs.fs-win-multi-byte-to-wide-char
              65001
              8
              (io.array-const-ptr bytes)
              -1
              (__tl_array-data wide)
              capacity)
            0)
          "encode archive fixture command line")
        wide))))

(unsafe
  (define (abort-child [child : i64] [message : (& str)]) : never
    (unsafe
      (win.win-terminate-process child 1)
      (win.win-close-handle child)
      (io.panic message))))

(unsafe
  (define (start-child
    [command : (& win.ProcessRuntimeCommand)]
    [flags : i32]
    [event : i64]) : i64
    (unsafe
      (let
        [line (wide-command command)]
        [failure (win.ProcessWindowsFailure "" 0 false "" 0)]
        [stdin (win.windows-duplicate-standard-handle -10 (&mut failure))]
        [stdout (win.windows-duplicate-standard-handle -11 (&mut failure))]
        [stderr (win.windows-duplicate-standard-handle -12 (&mut failure))]
        ;; STARTUPINFOW and PROCESS_INFORMATION on Windows x64.
        [startup : (Array u64 13) (make-array u64 13)]
        [info : (Array u64 3) (make-array u64 3)]
        (test.assert-true
          (and (!= stdin 0) (!= stdout 0) (!= stderr 0))
          "duplicate redirected standard handles")
        (when
          (!= event 0)
          (test.assert-true
            (and (!= (free-console) 0) (!= (alloc-console) 0))
            "allocate private console"))
        (set! (array-ref startup 0) (cast 104 : u64))
        (set! (array-ref startup 7) (shl (cast 0x100 : u64) 32))
        (set! (array-ref startup 10) (cast stdin : u64))
        (set! (array-ref startup 11) (cast stdout : u64))
        (set! (array-ref startup 12) (cast stderr : u64))
        (let
          [started
            (create-process
              0
              (__tl_array-data line)
              0
              0
              1
              flags
              0
              0
              (__tl_array-data startup)
              (__tl_array-data info))]
          (win.win-close-handle stdin)
          (win.win-close-handle stdout)
          (win.win-close-handle stderr)
          (test.assert-true (!= started 0) "start archive fixture child"))
        (let
          [child (cast (array-ref info 0) : i64)]
          [group (cast (array-ref info 2) : u32)]
          [code : (Array i32 1) (make-array i32 1)]
          (win.win-close-handle (cast (array-ref info 1) : i64))
          (when
            (!= event 0)
            (let
              [handles (array event child)]
              [ready
                (wait-for-handles
                  2
                  (ptr-cast (__tl_array-data handles) : (Ptr i64))
                  0
                  30000)]
              (unless
                (and
                  (= ready 0)
                  (!= (send-control-event ctrl-break-event group) 0))
                (abort-child
                  child
                  "archive fixture child did not reach Ctrl+Break handoff"))))
          (unless
            (and
              (= (win.win-wait-single child child-timeout-ms) 0)
              (!= (win.win-get-exit-code child (__tl_array-data code)) 0))
            (abort-child child "archive fixture child did not finish"))
          (win.win-close-handle child)
          (win.windows-exit-dword->status (array-ref code 0)))))))

(define (make-command [exe : String] [args : win.ProcessRuntimeStringList]) : win.ProcessRuntimeCommand
  (win.command-full exe args (win.no-string) (win.env-empty) (win.no-string)))

(define (run-detached-build [compiler : (& str)] [manifest : (& str)]) : i64
  (let
    [args
      (win.args-cons
        "build"
        (win.args-cons
          "--manifest-path"
          (win.args-cons
            (string.copy manifest)
            (win.args-cons
              "--target"
              (win.args-cons
                "windows-x86_64"
                (win.args-cons
                  "--no-prebuilt-stdlib"
                  (win.args-cons
                    "--opt-level"
                    (win.args-cons
                      "0"
                      (win.args-cons
                        "--message-format"
                        (win.args-cons "json" (win.args-empty)))))))))))]
    [command (make-command (string.copy compiler) args)]
    (unsafe
      (start-child (& command) detached-process 0))))

(define (send-break-to-fixture [mode : (& str)] [root : (& str)]) : i64
  (let
    [name
      (str_cat.str-cat
        "Local\\TypeLispArchiveCancel-"
        (string.int->string (cast (fs.fs-windows-get-current-process-id) : i64)))]
    [args
      (win.args-cons
        "child"
        (win.args-cons
          (string.copy mode)
          (win.args-cons
            (string.copy root)
            (win.args-cons (string.copy (& name)) (win.args-empty)))))]
    [command (make-command (string.copy (io.arg 0)) args)]
    (unsafe
      (let
        [event (open-ready-event (& name))]
        [status (start-child (& command) new-process-group event)]
        (win.win-close-handle event)
        status))))

(unsafe
  (extern (set-file-attributes [path : (Ptr u8)] [attributes : u32]) : i32 (:symbol "SetFileAttributesA")))

(define (make-read-only [path : (& str)]) : i64
  (let
    [bytes (io.c-string path)]
    (test.assert-true
      (unsafe
        (!= (set-file-attributes (io.array-const-ptr bytes) 1) 0))
      "set read-only file attribute")
    0))

(define (main) : i64
  (let
    [mode (io.arg 1)]
    (cond
      [(string.eq mode "detached") (run-detached-build (io.arg 2) (io.arg 3))]
      [(string.eq mode "read-only") (make-read-only (io.arg 2))]
      [(string.eq mode "child")
        (run-publication (io.arg 2) (io.arg 3) (io.arg 4))]
      [(or (string.eq mode "rollback") (string.eq mode "post-commit"))
        (send-break-to-fixture mode (io.arg 2))]
      [else (io.panic "expected detached, read-only, rollback, or post-commit")])))