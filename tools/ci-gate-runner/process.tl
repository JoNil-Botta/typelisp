;; A process result is an unsigned Windows exit (or a POSIX shell exit);
;; negative statuses are infrastructure failures and can never match a case.
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.process as child)
(import stdlib.string)
(import stdlib.thread)
(import stdlib.vector)
(import (vector.vector String) as words)
(cfg windows (import stdlib.process_runtime as runtime))
(cfg windows (import stdlib.time))

(defenum MaybeWorker
  (Empty)
  (Live thread.ThreadString))

(define (cleanup-maybe-worker [slot : MaybeWorker]) : unit
  (match slot
    [(MaybeWorker.Empty) unit]
    [(MaybeWorker.Live handle)
      (match (thread.join-string handle)
        [(thread.ThreadStringJoinOk _) unit]
        [(thread.ThreadStringJoinErr _) unit])]))

(defstruct WorkerHandle
  (:cleanup cleanup-worker-handle)
  (slot MaybeWorker (:cleanup cleanup-maybe-worker)))

(import (vector.vector WorkerHandle) as workers)

(define launch-failed : i64
  -1)
(define timed-out : i64
  -2)
(define watchdog : String
  "")

(define (set-watchdog! [path : String]) : unit
  (set! watchdog path))

(define (write-text! [path : (& path str)] [text : (& text str)]) : bool
  (match (io.try-write-file path (byte_buf.str-as-bytes text))
    [(io.OkIoUnit) true]
    [(io.ErrIoUnit error)
      (io.eprintln "ci-gate-runner: {}" (io.error-message error))
      false]))

(define (read-text [path : (& path str)]) : String
  (let
    [bytes : byte_buf.ByteBuf (io.read-file (string.copy path))]
    (byte_buf.bytes-to-string (byte_buf.as-bytes (& bytes)))))

(define (split [text : (& text str)] [separator : u8]) : words.Vec
  (let
    [fields : words.Vec (words.new)]
    [length : i64 (string.string-length text)]
    [start : i64 0]
    [end : i64 (string.index-of-byte text 0 separator)]
    (while (>= end 0)
      (words.push-ref!
        (&mut fields)
        (string.substring text start (- end start)))
      (set! start (+ end 1))
      (set! end (string.index-of-byte text start separator)))
    (words.push-ref!
      (&mut fields)
      (string.substring text start (- length start)))
    fields))

(define (read-lines [path : (& path str)]) : words.Vec
  (let
    [text : String (read-text path)]
    [len : i64 (string.string-length (& text))]
    (if (= len 0)
      (words.new)
      (split
        (if (= (string.string-ref (& text) (- len 1)) '\n')
          (string.substring-view (& text) 0 (- len 1))
          (& text))
        (cast 10 : u8)))))

(define (number [value : (& value str)] [max : i64]) : i64
  (let
    [length : i64 (string.string-length value)]
    [index : i64 0]
    [result : i64 0]
    (when (= length 0) (return -1))
    (while (< index length)
      (let
        [digit : i64 (- (cast (string.string-ref value index) : i64) 48)]
        (when (or (< digit 0) (> digit 9) (> result (/ max 10))) (return -1))
        (set! result (+ (* result 10) digit))
        (when (> result max) (return -1)))
      (set! index (+ index 1)))
    result))

(define (file-empty? [path : (& path str)]) : bool
  (let
    [metadata : fs.FsFileMetadataProbe (fs.file-metadata-probe path)]
    (and (= metadata.status 0) (= metadata.size 0))))

(define (status-text [status : i64]) : String
  (cond
    [(= status timed-out) "timeout"]
    [(< status 0) "launch-failed"]
    [else (string.int->string status)]))

;; Reuse the shell route's exact toolchain arguments and archive detection.
;; Read once per invocation and propagate an unreadable assembly as a failure.
(defstruct Assembly
  (ok bool)
  (entry String)
  (needs-archive bool))

(define (contains-line? [text : (& text str)] [line : (& line str)]) : bool
  (let
    [length : i64 (string.string-length text)]
    [line-length : i64 (string.string-length line)]
    [start : i64 0]
    (while (< start length)
      (let
        [end : i64 (string.index-of-byte text start (cast 10 : u8))]
        (when
          (and
            (=
              (-
                (if (< end 0)
                  length
                  end)
                start)
              line-length)
            (string.is-string-prefix-at text line start))
          (return true))
        (set!
          start
          (if (< end 0)
            length
            (+ end 1)))))
    false))

(define (archive-token? [line : (& line str)]) : bool
  (let
    [prefixes : (Array String 9)
      (array
        "tl_oom_abort"
        "tl_region_abort"
        "tl_windows_allocation_abort"
        "tl_oob_abort"
        "tl_oob_abort_at"
        "tl_c_fn_null_abort"
        "tl_panic_at"
        "_tl_stdlib_"
        "_tl___tl_mod_init_stdlib_")]
    [length : i64 (string.string-length line)]
    [offset : i64 0]
    (while (< offset length)
      (let
        [first : char (string.string-ref line offset)]
        (when
          (or (= first 't') (= first '_'))
          (let
            [index : i64 0]
            (while (< index 9)
              (when
                (string.is-string-prefix-at
                  line
                  (& (array-ref prefixes index))
                  offset)
                (return true))
              (set! index (+ index 1))))))
      ;; The shell checks the start of each line or a whitespace-delimited token.
      (let
        [next : i64 (+ offset 1)]
        (while (and
          (< next length)
          (let
            [prev : char (string.string-ref line (- next 1))]
            (not
              (or
                (= prev ' ')
                (and (>= (cast prev : i64) 9) (<= (cast prev : i64) 13))))))
          (set! next (+ next 1)))
        (set! offset next)))
    false))

(define (assembly [path : (& path str)] [have-archive : bool]) : Assembly
  (match (io.try-read-file path)
    [(io.ErrIoBytes error)
      (io.eprintln "ci-gate-runner: {}" (io.error-message error))
      (Assembly false "" false)]
    [(io.OkIoBytes bytes)
      (let
        [text : String (byte_buf.bytes-to-string (byte_buf.as-bytes (& bytes)))]
        [entry : String
          (if (or
            (contains-line? (& text) "_tl_start:")
            (not (contains-line? (& text) "_start:")))
            "_tl_start"
            "_start")]
        (Assembly
          true
          entry
          (and
            have-archive
            (not (contains-line? (& text) "tl_oom_abort:"))
            (archive-token? (& text)))))]))

(cfg
  (not windows)
  (define (run
    [exe : (& exe str)]
    [args : (& args words.Vec)]
    [stem : (& stem str)]
    [seconds : i64]) : i64
    (let
      [command : child.ProcessCommand
        (if (> seconds 0)
          (let
            [argv : words.Vec (words.new)]
            [index : i64 0]
            (words.push-ref! (&mut argv) "--verbose")
            (words.push-ref! (&mut argv) "--kill-after=2")
            (words.push-ref! (&mut argv) (string.int->string seconds))
            (words.push-ref! (&mut argv) (string.copy exe))
            (while (< index (words.len args))
              (words.push-ref! (&mut argv) (words.get args index ""))
              (set! index (+ index 1)))
            (child.command-with-env
              (child.command-from-argv-vec (string.copy (& watchdog)) (& argv))
              "LC_ALL"
              "C"))
          (child.command-from-argv-vec (string.copy exe) args))]
      (match (child.output (child.command-with-stdin command ""))
        [(child.ErrProcessOutput error)
          (write-text! (string.append stem ".out") "")
          (write-text! (string.append stem ".err") (child.error-message error))
          launch-failed]
        [(child.OkProcessOutput output)
          (let
            [status : i64 (child.output-status (& output))]
            [err : String (child.output-stderr (& output))]
            [out-ok : bool
              (write-text!
                (string.append stem ".out")
                (child.output-stdout (& output)))]
            [err-ok : bool (write-text! (string.append stem ".err") (& err))]
            (cond
              [(not (and out-ok err-ok)) launch-failed]
              [(and
                  (> seconds 0)
                  (or (= status 124) (= status 137))
                  (string.contains (& err) "timeout: sending signal "))
                timed-out]
              [(and
                  (> seconds 0)
                  (>= status 125)
                  (<= status 127)
                  (string.is-string-prefix-at (& err) "timeout: " 0))
                launch-failed]
              [else status]))]))))

;; A single queue is live at a time in each runner. Readers only borrow the
;; published action and its immutable data, and each worker owns its scratch.
(define queue-next : i64
  0)
(define queue-size : i64
  0)

(define (noop [_index : i64]) : bool
  true)

(define queue-action : (-> i64 bool)
  noop)

(define (work) : String
  (let
    [failed : bool false]
    [index : i64
      (unsafe
        (atomic-fetch-add! (ptr-addr-of queue-next) 1))]
    (while (< index queue-size)
      (unless (queue-action index) (set! failed true))
      (set!
        index
        (unsafe
          (atomic-fetch-add! (ptr-addr-of queue-next) 1))))
    (if failed
      "failed"
      "ok")))

(define (run-queue [size : i64] [width : i64] [action : (-> i64 bool)]) : bool
  (let
    [handles : workers.Vec (workers.new)]
    [count : i64
      (if (< width size)
        width
        size)]
    [ok : bool true]
    (set! queue-next 0)
    (set! queue-size size)
    (set! queue-action action)
    (while (< (workers.len (& handles)) (- count 1))
      (match (thread.spawn-string
        (lambda () : String
          ;; run-queue publishes queue-*/watchdog before spawning and joins all workers before returning.
          (unsafe
            (work))))
        [(thread.ThreadStringSpawnOk handle)
          (workers.push-ref!
            (&mut handles)
            (WorkerHandle (MaybeWorker.Live handle)))]
        [(thread.ThreadStringSpawnErr message)
          (io.eprintln "ci-gate-runner: {}" (& message))
          (set! ok false)
          (set! count 1)]))
    (unless (string.eq (work) "ok") (set! ok false))
    (with
      ([iter (workers.into-iterator handles) workers.cleanup-into-iter])
      (let
        [done : bool false]
        (while (not done)
          (match (workers.into-next (&mut iter))
            [(workers.IntoNext.Done) (set! done true)]
            [(workers.IntoNext.Item item)
              (let
                [taken : MaybeWorker (replace! item.slot (MaybeWorker.Empty))]
                (cleanup-worker-handle item)
                (match taken
                  [(MaybeWorker.Live handle)
                    (match (thread.join-string handle)
                      [(thread.ThreadStringJoinOk result)
                        (unless (string.eq (& result) "ok") (set! ok false))]
                      [(thread.ThreadStringJoinErr message)
                        (io.eprintln "ci-gate-runner: {}" (& message))
                        (set! ok false)])]
                  [(MaybeWorker.Empty)
                    (io.eprintln "ci-gate-runner: missing worker handle")
                    (set! ok false)]))]))))
    ok))

;; Win64 structures below use their documented sizes and alignment. Restrict
;; inheritance to this launch's three stream handles so simultaneous jobs
;; cannot keep another process's output open.
(cfg
  windows
  (unsafe
    (extern (win-wide
      [page : u32]
      [flags : u32]
      [input : (Ptr u8)]
      [length : i32]
      [output : (MutPtr u16)]
      [capacity : i32]) : i32 (:symbol "MultiByteToWideChar"))))

(cfg
  windows
  (unsafe
    (extern (win-file
      [path : i64]
      [access : u32]
      [share : u32]
      [security : i64]
      [creation : u32]
      [flags : u32]
      [template : i64]) : i64 (:symbol "CreateFileW"))))

(cfg
  windows
  (unsafe
    (extern (win-create
      [image : i64]
      [line : i64]
      [process-security : i64]
      [thread-security : i64]
      [inherit : i32]
      [flags : u32]
      [environment : i64]
      [cwd : i64]
      [startup : i64]
      [info : i64]) : i32 (:symbol "CreateProcessW"))))

(cfg
  windows
  (unsafe
    (extern (win-job [attributes : i64] [name : i64]) : i64 (:symbol "CreateJobObjectW"))))

(cfg
  windows
  (unsafe
    (extern (win-job-set [job : i64] [class : i32] [info : i64] [bytes : u32]) : i32 (:symbol "SetInformationJobObject"))))

(cfg
  windows
  (unsafe
    (extern (win-job-assign [job : i64] [process : i64]) : i32 (:symbol "AssignProcessToJobObject"))))

(cfg
  windows
  (unsafe
    (extern (win-resume [thread : i64]) : u32 (:symbol "ResumeThread"))))

(cfg
  windows
  (unsafe
    (extern (win-terminate [process : i64] [code : u32]) : i32 (:symbol "TerminateProcess"))))

(cfg
  windows
  (unsafe
    (extern (win-init-attributes
      [attributes : i64]
      [count : u32]
      [flags : u32]
      [size : (MutPtr i64)]) : i32 (:symbol "InitializeProcThreadAttributeList"))))

(cfg
  windows
  (unsafe
    (extern (win-update-attributes
      [attributes : i64]
      [flags : u32]
      [attribute : i64]
      [value : i64]
      [bytes : i64]
      [previous : i64]
      [returned : i64]) : i32 (:symbol "UpdateProcThreadAttribute"))))

(cfg
  windows
  (unsafe
    (extern (win-delete-attributes [attributes : i64]) : unit (:symbol "DeleteProcThreadAttributeList"))))

(cfg
  windows
  (unsafe
    (extern (win-last-error) : u32 (:symbol "GetLastError"))))

(cfg
  windows
  (unsafe
    (define (wide [text : (& text str)]) : (__tl_dyn-array u16)
      (unsafe
        (let
          [bytes : (__tl_dyn-array u8) (io.c-string text)]
          ;; Each UTF-8 byte needs at most one UTF-16 code unit.
          [capacity : i64 (array-length bytes)]
          [out : (__tl_dyn-array u16) (__tl_make-array u16 capacity)]
          (if (=
            (win-wide
              65001
              8
              (io.array-const-ptr bytes)
              -1
              (__tl_array-data out)
              (cast capacity : i32))
            0)
            (__tl_make-array u16 0)
            out))))))

(cfg
  windows
  (unsafe
    (define (open-stream [path : (& path str)] [input : bool]) : i64
      (unsafe
        (let
          [name : (__tl_dyn-array u16) (wide path)]
          ;; SECURITY_ATTRIBUTES with bInheritHandle = TRUE.
          [security : (Array u64 3)
            (array (cast 24 : u64) (cast 0 : u64) (cast 1 : u64))]
          (if (= (array-length name) 0)
            -1
            (win-file
              (cast (ptr->int (__tl_array-data name)) : i64)
              (if input
                0x80000000
                0x40000000)
              3
              (cast (ptr->int (ptr-addr-of security)) : i64)
              (if input
                3
                2)
              0x80
              0)))))))

(cfg
  windows
  (unsafe
    (define (close-stream [handle : i64]) : unit
      (unsafe
        (if (= handle -1)
          unit
          (begin
            (runtime.win-close-handle handle)
            unit))))))

(cfg
  windows
  (unsafe
    (extern (win-job-query
      [job : i64]
      [class : i32]
      [info : i64]
      [bytes : u32]
      [returned : i64]) : i32 (:symbol "QueryInformationJobObject"))))

;; The root may exit while a descendant still writes to the inherited files.
;; Preserve the same deadline for that stream drain and kill the job on error.
(cfg
  windows
  (unsafe
    (define (drain-job [job : i64] [deadline : i64]) : i64
      (unsafe
        (let
          ;; JOBOBJECT_BASIC_ACCOUNTING_INFORMATION, ActiveProcesses at offset 40.
          [accounting : (Array u64 6) (make-array u64 6)]
          (while true
            (when
              (=
                (win-job-query
                  job
                  1
                  (cast (ptr->int (ptr-addr-of accounting)) : i64)
                  48
                  0)
                0)
              (return launch-failed))
            (when
              (= (bit-and (array-ref accounting 5) 0xffffffff) 0)
              (return 0))
            (when
              (>= deadline 0)
              (let
                [now : i64 (time.ms-or (time.monotonic-ms) -1)]
                (when (< now 0) (return launch-failed))
                (when (>= now deadline) (return timed-out))))
            (match (time.sleep-ms 1)
              [(time.OkTimeUnit) unit]
              [(time.ErrTimeUnit _) (return launch-failed)]))
          launch-failed)))))

(cfg
  windows
  (unsafe
    (define (resume-and-wait
      [job : i64]
      [process : i64]
      [worker : i64]
      [seconds : i64]) : i64
      (unsafe
        (let
          [start : i64
            (if (> seconds 0)
              (time.ms-or (time.monotonic-ms) -1)
              0)]
          (when
            (or (< start 0) (= (win-resume worker) 0xffffffff))
            (return launch-failed))
          (let
            [timeout-ms : i64 (* seconds 1000)]
            [wait : i32
              (runtime.win-wait-single
                process
                (if (= timeout-ms 0)
                  -1
                  (cast timeout-ms : i32)))]
            [code : i32 0]
            (cond
              [(= wait 258) timed-out]
              [(or
                  (!= wait 0)
                  (= (runtime.win-get-exit-code process (ptr-addr-of code)) 0))
                launch-failed]
              [else
                (let
                  [status : i64
                    (drain-job
                      job
                      (if (= seconds 0)
                        -1
                        (+ start timeout-ms)))]
                  (if (= status 0)
                    (runtime.windows-exit-dword->status code)
                    status))])))))))

(cfg
  windows
  (unsafe
    (define (run-suspended
      [image : i64]
      [line : i64]
      [startup : i64]
      [seconds : i64]) : i64
      (unsafe
        (let
          [info : (Array u64 3) (make-array u64 3)]
          [limits : (Array u64 18) (make-array u64 18)]
          [job : i64 (win-job 0 0)]
          (when (= job 0) (return launch-failed))
          ;; JOBOBJECT_EXTENDED_LIMIT_INFORMATION, LimitFlags at offset 16.
          (set! (array-ref limits 2) 0x2000)
          (let
            [status : i64 launch-failed]
            (when
              (and
                (!=
                  (win-job-set
                    job
                    9
                    (cast (ptr->int (ptr-addr-of limits)) : i64)
                    144)
                  0)
                (!=
                  (win-create
                    image
                    line
                    0
                    0
                    1
                    0x80004
                    0
                    0
                    startup
                    (cast (ptr->int (ptr-addr-of info)) : i64))
                  0))
              (let
                [process : i64 (cast (array-ref info 0) : i64)]
                [worker : i64 (cast (array-ref info 1) : i64)]
                (if (= (win-job-assign job process) 0)
                  (begin
                    (win-terminate process 1)
                    unit)
                  (set! status (resume-and-wait job process worker seconds)))
                (runtime.win-close-handle worker)
                ;; Closing the job kills its descendants, including on timeout.
                (runtime.win-close-handle job)
                (set! job 0)
                (when
                  (< status 0)
                  (begin
                    (runtime.win-wait-single process 2000)
                    unit))
                (runtime.win-close-handle process)
                unit))
            (when
              (!= job 0)
              (begin
                (runtime.win-close-handle job)
                unit))
            status))))))

(cfg
  windows
  (unsafe
    (define (spawn-windows
      [exe : (& exe str)]
      [args : (& args words.Vec)]
      [stdin : i64]
      [stdout : i64]
      [stderr : i64]
      [seconds : i64]) : i64
      (unsafe
        (let
          [command : child.ProcessCommand
            (child.command-from-argv-vec (string.copy exe) args)]
          [valid : bool (child.command-valid? (& command))]
          [raw : runtime.ProcessRuntimeCommand (child.runtime-command command)]
          (when
            (or
              (not valid)
              (runtime.maybe-string-info-present?
                (&
                  (runtime.maybe-string-info
                    (runtime.windows-cmdline-error (& raw))))))
            (return launch-failed))
          (let
            [image : (__tl_dyn-array u16) (wide exe)]
            [line : (__tl_dyn-array u16)
              (wide (runtime.windows-cmdline (& raw)))]
            [handles : (Array i64 3) (array stdin stdout stderr)]
            [startup : (Array u64 14) (make-array u64 14)]
            [size : i64 0]
            (when
              (or (= (array-length image) 0) (= (array-length line) 0))
              (return launch-failed))
            (win-init-attributes 0 1 0 (ptr-addr-of size))
            (when (<= size 0) (return launch-failed))
            (let
              [buffer : (__tl_dyn-array u64)
                (__tl_make-array u64 (/ (+ size 7) 8))]
              [attributes : i64
                (cast (ptr->int (__tl_array-data buffer)) : i64)]
              (when
                (= (win-init-attributes attributes 1 0 (ptr-addr-of size)) 0)
                (return launch-failed))
              (let
                [status : i64 launch-failed]
                ;; STARTUPINFOEXW, STARTF_USESTDHANDLES and HANDLE_LIST.
                (set! (array-ref startup 0) 112)
                (set! (array-ref startup 7) 0x10000000000)
                (set! (array-ref startup 10) (cast stdin : u64))
                (set! (array-ref startup 11) (cast stdout : u64))
                (set! (array-ref startup 12) (cast stderr : u64))
                (set! (array-ref startup 13) (cast attributes : u64))
                (when
                  (!=
                    (win-update-attributes
                      attributes
                      0
                      0x20002
                      (cast (ptr->int (ptr-addr-of handles)) : i64)
                      24
                      0
                      0)
                    0)
                  (set!
                    status
                    (run-suspended
                      (cast (ptr->int (__tl_array-data image)) : i64)
                      (cast (ptr->int (__tl_array-data line)) : i64)
                      (cast (ptr->int (ptr-addr-of startup)) : i64)
                      seconds)))
                (win-delete-attributes attributes)
                status))))))))

(cfg
  windows
  (define (run
    [exe : (& exe str)]
    [args : (& args words.Vec)]
    [stem : (& stem str)]
    [seconds : i64]) : i64
    (unsafe
      (let
        [stdin : i64 (open-stream "NUL" true)]
        [stdout : i64 (open-stream (string.append stem ".out") false)]
        [stderr : i64 (open-stream (string.append stem ".err") false)]
        [status : i64
          (if (or (= stdin -1) (= stdout -1) (= stderr -1))
            launch-failed
            (spawn-windows exe args stdin stdout stderr seconds))]
        (when
          (= status launch-failed)
          (io.eprintln
            "ci-gate-runner: Windows launch/wait failed for {} (Win32 {})"
            exe
            (win-last-error)))
        (close-stream stdin)
        (close-stream stdout)
        (close-stream stderr)
        status))))

;; `manifest` is the default-manifest `.res` a Windows link adds, as the
;; driver does (scripts/lib-pe-resources.sh), or "".
(defstruct Toolchain
  (assembler String)
  (linker String)
  (archive String)
  (stack String)
  (manifest String))

(define (program-path [stem : (& stem str)]) : String
  (cfg windows (string.append stem ".exe") (string.copy stem)))

(define (dump-streams [stem : (& stem str)]) : unit
  (for [suffix (array ".out" ".err")]
    (let
      [path : String (string.append stem (& suffix))]
      (when (> (fs.file-size (& path)) 0) (io.print-error (read-text (& path))))))
  unit)

(define (link-object
  [stem : (& stem str)]
  [tools : (& tools Toolchain)]
  [entry : (& entry str)]
  [needs-archive : bool]
  [spmd : bool]
  [seconds : i64]) : bool
  (let
    [obj : String (string.append stem (cfg windows ".obj" ".o"))]
    [exe : String (program-path stem)]
    [ld-stem : String (string.append stem ".link")]
    [link-args : words.Vec (words.new)]
    (cfg
      windows
      (begin
        (if spmd
          (begin
            (words.push-ref! (&mut link-args) "/NOLOGO")
            (words.push-ref! (&mut link-args) "/Brepro")
            (words.push-ref! (&mut link-args) "/OPT:REF"))
          (words.push-ref! (&mut link-args) "-NOLOGO"))
        (words.push-ref! (&mut link-args) obj)
        (unless
          (string.eq (& tools.manifest) "")
          (words.push-ref! (&mut link-args) (string.copy (& tools.manifest))))
        (when
          needs-archive
          (words.push-ref! (&mut link-args) (string.copy (& tools.archive)))
          (unless spmd (words.push-ref! (&mut link-args) "-OPT:REF")))
        (words.push-ref!
          (&mut link-args)
          (string.append
            (if spmd
              "/OUT:"
              "-OUT:")
            (& exe)))
        (if spmd
          (begin
            (words.push-ref! (&mut link-args) "/SUBSYSTEM:CONSOLE")
            (words.push-ref! (&mut link-args) "/ENTRY:_tl_start")
            (words.push-ref! (&mut link-args) "/NODEFAULTLIB")
            (words.push-ref! (&mut link-args) "/DYNAMICBASE:NO")
            (words.push-ref!
              (&mut link-args)
              (string.append "/STACK:" (& tools.stack))))
          (begin
            (words.push-ref! (&mut link-args) "-SUBSYSTEM:CONSOLE")
            (words.push-ref!
              (&mut link-args)
              (string.append "-STACK:" (& tools.stack)))
            (words.push-ref! (&mut link-args) "-ENTRY:_tl_start")
            (words.push-ref! (&mut link-args) "-NODEFAULTLIB")))
        (words.push-ref! (&mut link-args) "kernel32.lib")
        (words.push-ref! (&mut link-args) "ntdll.lib"))
      (begin
        (words.push-ref! (&mut link-args) obj)
        (words.push-ref! (&mut link-args) "-o")
        (words.push-ref! (&mut link-args) exe)
        (words.push-ref! (&mut link-args) "-static")
        (when
          needs-archive
          (for [flag
            (array
              "-z"
              "noexecstack"
              "--gc-sections"
              "-z"
              "start-stop-gc"
              "--start-group")]
            (words.push-ref! (&mut link-args) flag))
          (words.push-ref! (&mut link-args) (string.copy (& tools.archive)))
          (words.push-ref! (&mut link-args) "--end-group"))
        (words.push-ref! (&mut link-args) "-e")
        (words.push-ref! (&mut link-args) (string.copy entry))))
    (let
      [status : i64 (run (& tools.linker) (& link-args) (& ld-stem) seconds)]
      (if (and
        (= status 0)
        (or (not spmd) (file-empty? (string.append (& ld-stem) ".err"))))
        true
        (begin
          (io.eprintln
            "[ci-gate-runner] {} link failed ({})"
            stem
            (status-text status))
          (dump-streams (& ld-stem))
          false)))))

(define (assemble-link
  [stem : (& stem str)]
  [tools : (& tools Toolchain)]
  [spmd : bool]
  [seconds : i64]) : bool
  (let
    [asm : String (string.append stem ".s")]
    [obj : String (string.append stem (cfg windows ".obj" ".o"))]
    [as-stem : String (string.append stem ".assemble")]
    [as-args : words.Vec (words.new)]
    (cfg
      windows
      (words.push-ref! (&mut as-args) "assemble")
      (when spmd (words.push-ref! (&mut as-args) "assemble")))
    (words.push-ref! (&mut as-args) (string.copy (& asm)))
    (words.push-ref! (&mut as-args) "-o")
    (words.push-ref! (&mut as-args) (string.copy (& obj)))
    (cfg
      windows
      (begin
        (words.push-ref! (&mut as-args) "--target")
        (words.push-ref! (&mut as-args) "windows-x86_64")))
    (let
      [status : i64 (run (& tools.assembler) (& as-args) (& as-stem) seconds)]
      (unless
        (and
          (= status 0)
          (or (not spmd) (file-empty? (string.append (& as-stem) ".err"))))
        (io.eprintln
          "[ci-gate-runner] {} assemble failed ({})"
          stem
          (status-text status))
        (dump-streams (& as-stem))
        (return false)))
    (let
      [facts : Assembly
        (assembly (& asm) (> (string.string-length (& tools.archive)) 0))]
      (and
        facts.ok
        (link-object
          stem
          tools
          (& facts.entry)
          facts.needs-archive
          spmd
          seconds)))))