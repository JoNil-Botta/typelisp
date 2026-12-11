(import stdlib.byte_buf)
(import stdlib.env)
(import stdlib.io)
(import stdlib.msvc)
(import stdlib.process)
(import stdlib.process_runtime)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.test)
(import stdlib.time)
(import stdlib.vector)
(import (vector.vector String) as svec)

(define (assert-owned-string-eq
  [actual : String]
  [expected : String]
  [message : String]) : unit
  (test.assert-string-eq (& actual) (& expected) message))

(define (assert-u8-eq [actual : u8] [expected : i64] [message : String]) : unit
  (test.assert-i64-eq (cast actual : i64) expected message))

(define (assert-process-ok
  [result : process.ResultProcessOutput]
  [expected-status : i64]
  [expected-stdout : String]
  [expected-stderr : String]
  [message : String]) : unit
  (test.assert-true
    (process.result-output-eq?
      result
      expected-status
      expected-stdout
      expected-stderr)
    message))

(define (assert-process-spawn-failed
  [result : process.ResultProcessOutput]
  [message : String]) : unit
  (assert-owned-string-eq
    (process.result-error-message-or result "<process-ok>")
    (cfg windows "process: CreateProcessA failed (2)" "process: spawn failed")
    message))

(define (assert-process-spawned
  [result : process.ResultProcessOutput]
  [message : String]) : unit
  (match result
    [(OkProcessOutput _) unit]
    [(ErrProcessOutput _) (io.panic message)]))

(define (assert-process-child-ok
  [result : process.ResultProcessChild]
  [message : String]) : process.ProcessChild
  (match result
    [(OkProcessChild child) child]
    [(ErrProcessChild error)
      (io.panic (str_cat.str-cat message (process.error-message error)))]))

(define (assert-process-child-spawn-failed
  [result : process.ResultProcessChild]
  [message : String]) : unit
  (assert-owned-string-eq
    (process.child-result-error-message-or result "<process-ok>")
    (cfg windows "process: CreateProcessA failed (2)" "process: spawn failed")
    message))

(define (process-runtime-simple-command) : process.ProcessCommand
  (process.command
    "/usr/bin/printf"
    (process.args-single "typelisp-process-runtime")))

(define (process-runtime-printf-command [text : String]) : process.ProcessCommand
  (process.command "/usr/bin/printf" (process.args-single text)))

(define (process-runtime-cwd-command) : process.ProcessCommand
  (process.command-with-cwd
    (process.command
      "/usr/bin/test"
      (process.args-cons "-f" (process.args-single "process.tl")))
    "stdlib"))

(define (process-runtime-env-command) : process.ProcessCommand
  (process.command-with-env
    (process.command
      "/usr/bin/printenv"
      (process.args-single "TYPELISP_PROCESS_RUNTIME_ENV"))
    "TYPELISP_PROCESS_RUNTIME_ENV"
    "process-env-value"))

(define (process-runtime-env-override-command) : process.ProcessCommand
  (process.command-with-env
    (process.command
      "/usr/bin/printenv"
      (process.args-single "TYPELISP_STDLIB_TEST_VALUE"))
    "TYPELISP_STDLIB_TEST_VALUE"
    "process-override"))

;: Read the process environment without a command-local override.
(define (process-runtime-inherited-mutation-command) : process.ProcessCommand
  (if (string.eq (env.path-list-separator) ";")
    (process.command
      "C:\\Windows\\System32\\cmd.exe"
      (process.args-cons
        "/C"
        (process.args-cons
          "echo %TYPELISP_PROCESS_RUNTIME_MUTATED%"
          (process.args-empty))))
    (process.command
      "/usr/bin/printenv"
      (process.args-single "TYPELISP_PROCESS_RUNTIME_MUTATED"))))

(define (process-runtime-env-vec-command) : process.ProcessCommand
  (let
    [env : process.ProcessEnvVec (process.env-vec-new)]
    (process.env-vec-append!
      (&mut env)
      "TYPELISP_PROCESS_RUNTIME_ENV_VEC"
      "process-env-vec-value")
    (process.command-with-env-vec
      (process.command
        "/usr/bin/printenv"
        (process.args-single "TYPELISP_PROCESS_RUNTIME_ENV_VEC"))
      (& env))))

(define (process-runtime-argv-vec-command) : process.ProcessCommand
  (let
    [argv : svec.Vec (svec.with-capacity 3)]
    (svec.push-ref! (&mut argv) "%s:%s")
    (svec.push-ref! (&mut argv) "argv")
    (svec.push-ref! (&mut argv) "vec")
    (process.command-from-argv-vec "/usr/bin/printf" (& argv))))

(define (process-runtime-stdin-command) : process.ProcessCommand
  (process.command-with-stdin
    (process.command "/usr/bin/cat" (process.args-empty))
    "stdin-from-typelisp"))

(define (process-runtime-large-stdin-from [text : String] [i : i64]) : String
  (if (>= i 17)
    text
    (process-runtime-large-stdin-from (str_cat.str-cat text text) (+ i 1))))

(define (process-runtime-large-stdin) : String
  (process-runtime-large-stdin-from "a" 0))

(define (process-runtime-stdin-ignored-command) : process.ProcessCommand
  (process.command-with-stdin
    (process.command "/usr/bin/true" (process.args-empty))
    (process-runtime-large-stdin)))

(define (process-runtime-echo-stdin) : i64
  (while (not (io.stdin-eof?))
    (let
      [chunk : byte_buf.ByteBuf (io.read-stdin-bytes 65536)]
      (io.stdout-write (byte_buf.as-bytes (& chunk)))))
  0)

;: Child mode that never reads stdin and sleeps until it is terminated.
(define (process-runtime-hold-stdin) : i64
  (match (time.sleep-ms 30000)
    [_ 0]))

(define (process-runtime-stdin-of-size [size : i64]) : String
  (let
    [text : String "x"]
    (while (< (string-length (& text)) size)
      (set! text (str_cat.str-cat (string.copy (& text)) text)))
    (string.substring text 0 size)))

(define (process-runtime-start-with-stdin [mode : String] [input : String]) : process.ResultProcessChild
  (process.start
    (process.command-with-stdin
      (process.command (io.arg 0) (process.args-single mode))
      input)))

;; `start` must return before the child reads any input, so a deadline can
;; bound a child that never reads stdin larger than a pipe buffer.
(define (process-runtime-check-start-unread-stdin [size : i64]) : unit
  (with
    ([child
        (assert-process-child-ok
          (process-runtime-start-with-stdin
            "hold-stdin"
            (process-runtime-stdin-of-size size))
          "process start with unread stdin: ")
        process.cleanup-process-child])
    (match (process.wait-for (&mut child) 50)
      [(process.ProcessWaitTimeout moved)
        (with
          ([live moved process.cleanup-process-child])
          (assert-process-ok
            (process.terminate-and-wait (&mut live))
            (cfg windows 1 137)
            ""
            ""
            "process unread stdin child terminates"))]
      [(process.ProcessWaitErr error) (io.panic (process.error-message error))]
      [_ (io.panic "process unread stdin child should time out")])))

(define (process-runtime-check-start-echo-stdin [size : i64]) : unit
  (let
    [input : String (process-runtime-stdin-of-size size)]
    (with
      ([child
          (assert-process-child-ok
            (process-runtime-start-with-stdin
              "echo-stdin"
              (string.copy (& input)))
            "process start with echoed stdin: ")
          process.cleanup-process-child])
      (assert-process-ok
        (process.wait (&mut child))
        0
        input
        ""
        "process start delivers all stdin bytes"))))

;; 65536 bytes fill a default Linux pipe exactly; one more byte overflows it.
(define (process-runtime-check-start-stdin) : unit
  (process-runtime-check-start-echo-stdin 0)
  (process-runtime-check-start-echo-stdin 65536)
  (process-runtime-check-start-echo-stdin 65537)
  (process-runtime-check-start-unread-stdin 65536)
  (process-runtime-check-start-unread-stdin 65537)
  (process-runtime-check-start-unread-stdin 1048576))

(define (process-runtime-check-stdin [input : String]) : unit
  (let
    [command : process.ProcessCommand
      (process.command (io.arg 0) (process.args-single "echo-stdin"))]
    (assert-process-ok
      (process.output
        (process.command-with-stdin command (string.copy (& input))))
      0
      input
      ""
      "process stdin bytes through EOF")))

(define (process-runtime-windows-command) : process.ProcessCommand
  (process.command
    "C:\\Windows\\System32\\cmd.exe"
    (process.args-cons
      "/C"
      (process.args-cons
        "echo stdout=ok&& 1>&2 echo stderr=err&& exit /b 7"
        (process.args-empty)))))

(define (process-runtime-windows-env-command) : process.ProcessCommand
  (process.command-with-env
    (process.command
      "C:\\Windows\\System32\\cmd.exe"
      (process.args-cons
        "/C"
        (process.args-cons
          "echo %TYPELISP_PROCESS_RUNTIME_ENV%"
          (process.args-empty))))
    "TYPELISP_PROCESS_RUNTIME_ENV"
    "process-env-value"))

(define (process-runtime-windows-env-vec-command) : process.ProcessCommand
  (let
    [env : process.ProcessEnvVec (process.env-vec-new)]
    (process.env-vec-append!
      (&mut env)
      "TYPELISP_PROCESS_RUNTIME_ENV_VEC"
      "process-env-vec-value")
    (process.command-with-env-vec
      (process.command
        "C:\\Windows\\System32\\cmd.exe"
        (process.args-cons
          "/C"
          (process.args-cons
            "echo %TYPELISP_PROCESS_RUNTIME_ENV_VEC%"
            (process.args-empty))))
      (& env))))

(define (process-runtime-windows-argv-vec-command) : process.ProcessCommand
  (let
    [argv : svec.Vec (svec.with-capacity 2)]
    (svec.push-ref! (&mut argv) "/C")
    (svec.push-ref! (&mut argv) "echo argv-vec=ok")
    (process.command-from-argv-vec "C:\\Windows\\System32\\cmd.exe" (& argv))))

(define (process-runtime-windows-missing-command) : process.ProcessCommand
  (process.command
    "C:\\Windows\\System32\\definitely-missing-typelisp.exe"
    (process.args-empty)))

(define (assert-process-runtime-env-cstring) : unit
  (let
    [buf : (__tl_dyn-array u8)
      (unsafe
        (process_runtime.env-cstring "TL_TEST" "1"))]
    (test.assert-i64-eq (array-length buf) 10 "env cstring length")
    (assert-u8-eq (array-ref buf 0) 84 "env cstring T")
    (assert-u8-eq (array-ref buf 1) 76 "env cstring L")
    (assert-u8-eq (array-ref buf 2) 95 "env cstring underscore")
    (assert-u8-eq (array-ref buf 3) 84 "env cstring second T")
    (assert-u8-eq (array-ref buf 4) 69 "env cstring E")
    (assert-u8-eq (array-ref buf 5) 83 "env cstring S")
    (assert-u8-eq (array-ref buf 6) 84 "env cstring final T")
    (assert-u8-eq (array-ref buf 7) 61 "env cstring equals")
    (assert-u8-eq (array-ref buf 8) 49 "env cstring value")
    (assert-u8-eq (array-ref buf 9) 0 "env cstring nul")))

(define (assert-process-runtime-windows-msvc-env-output) : unit
  (let
    [target : String "x86_64-pc-windows-msvc"]
    [tool : String "link.exe"]
    (match (msvc.find-tool (& target) (& tool))
      [(OkMsvcTool resolved)
        (assert-process-spawned
          (process.output
            (process.command-with-env-list
              (process.command
                (msvc.tool-executable resolved)
                (process.args-cons
                  "/NOLOGO"
                  (process.args-cons "/?" (process.args-empty))))
              (msvc.tool-process-env resolved)))
          "windows msvc process env output")]
      [(ErrMsvcTool _) unit])))

(define (process-runtime-report-env) : i64
  (match (env.get "TYPELISP_PROCESS_RUNTIME_REMOVED")
    [(EnvNoString) (io.println "absent")]
    [(EnvSomeString value) (io.println "present:{}" value)])
  0)

(define (process-runtime-check-env-removal) : unit
  (let
    [parent-name : String
      (cfg
        windows
        "typelisp_process_runtime_removed"
        "TYPELISP_PROCESS_RUNTIME_REMOVED")]
    [name : String "TYPELISP_PROCESS_RUNTIME_REMOVED"]
    [command : process.ProcessCommand
      (process.command (io.arg 0) (process.args-single "report-env"))]
    (test.assert-true (env.set! (& parent-name) "late") "install a late value")
    (assert-process-ok
      (process.output
        (process.command-with-env-unsets
          (process.command (io.arg 0) (process.args-single "report-env"))
          (process.args-single (string.copy (& name)))))
      0
      "absent\n"
      ""
      "child removes an inherited value")
    (assert-process-ok
      (process.output
        (process.command-with-env-unsets
          (process.command-with-env command name "")
          (process.args-single "TYPELISP_PROCESS_RUNTIME_REMOVED")))
      0
      "present:\n"
      ""
      "an explicit empty override wins over removal")
    (test.assert-true
      (string.eq (env.var-value (& parent-name)) "late")
      "child removal leaves the parent intact")
    (env.unset! (& parent-name))
    unit))

(define (main) : i64
  (when
    (and (> (io.arg-count) 1) (string.eq (io.arg 1) "echo-stdin"))
    (return (process-runtime-echo-stdin)))
  (when
    (and (> (io.arg-count) 1) (string.eq (io.arg 1) "report-env"))
    (return (process-runtime-report-env)))
  (when
    (and (> (io.arg-count) 1) (string.eq (io.arg 1) "hold-stdin"))
    (return (process-runtime-hold-stdin)))
  (process-runtime-check-start-stdin)
  (process-runtime-check-stdin
    (process-runtime-large-stdin-from "stdin\0\r\n!" 0))
  (process-runtime-check-stdin "")
  (process-runtime-check-env-removal)
  (if (string.eq (env.path-list-separator) ";")
    (begin
      (test.assert-true
        (env.set! "TYPELISP_PROCESS_RUNTIME_MUTATED" "inherited-mutation")
        "windows process inherited env set")
      (assert-process-ok
        (process.output (process-runtime-inherited-mutation-command))
        0
        "inherited-mutation\r\n"
        ""
        "windows process inherits env mutation")
      (test.assert-true
        (env.unset! "TYPELISP_PROCESS_RUNTIME_MUTATED")
        "windows process inherited env unset")
      (assert-process-ok
        (process.output (process-runtime-windows-command))
        7
        "stdout=ok\r\n"
        "stderr=err\r\n"
        "windows process output capture")
      (assert-process-ok
        (process.output (process-runtime-windows-env-command))
        0
        "process-env-value\r\n"
        ""
        "windows process env list override")
      (assert-process-ok
        (process.output (process-runtime-windows-env-vec-command))
        0
        "process-env-vec-value\r\n"
        ""
        "windows process env vec override")
      (assert-process-ok
        (process.output (process-runtime-windows-argv-vec-command))
        0
        "argv-vec=ok\r\n"
        ""
        "windows process argv vec")
      (assert-process-spawn-failed
        (process.output (process-runtime-windows-missing-command))
        "windows process missing executable")
      (assert-process-child-spawn-failed
        (process.start (process-runtime-windows-missing-command))
        "windows async missing executable")
      (with
        ([child
            (assert-process-child-ok
              (process.start (process-runtime-windows-env-command))
              "windows async start: ")
            process.cleanup-process-child])
        (assert-process-ok
          (process.wait (&mut child))
          0
          "process-env-value\r\n"
          ""
          "windows async env override"))
      42)
    (begin
      (test.assert-true
        (env.set! "TYPELISP_PROCESS_RUNTIME_MUTATED" "inherited-mutation")
        "linux process inherited env set")
      (assert-process-ok
        (process.output (process-runtime-inherited-mutation-command))
        0
        "inherited-mutation\n"
        ""
        "linux process inherits env mutation")
      (test.assert-true
        (env.unset! "TYPELISP_PROCESS_RUNTIME_MUTATED")
        "linux process inherited env unset")
      (assert-process-ok
        (process.output (process-runtime-simple-command))
        0
        "typelisp-process-runtime"
        ""
        "process stdout capture")
      (assert-process-ok
        (process.output (process-runtime-cwd-command))
        0
        ""
        ""
        "process cwd")
      (assert-process-ok
        (process.output (process-runtime-env-command))
        0
        "process-env-value\n"
        ""
        "process env override")
      (assert-process-ok
        (process.output (process-runtime-env-override-command))
        0
        "process-override\n"
        ""
        "process env override replaces inherited")
      (assert-process-ok
        (process.output (process-runtime-env-vec-command))
        0
        "process-env-vec-value\n"
        ""
        "process env vec override")
      (assert-process-ok
        (process.output (process-runtime-argv-vec-command))
        0
        "argv:vec"
        ""
        "process argv vec")
      (assert-process-ok
        (process.output (process-runtime-stdin-command))
        0
        "stdin-from-typelisp"
        ""
        "process stdin")
      (assert-process-ok
        (process.output (process-runtime-stdin-ignored-command))
        0
        ""
        ""
        "process stdin ignored")
      (assert-process-ok
        (process.output (process.command "/usr/bin/false" (process.args-empty)))
        1
        ""
        ""
        "process nonzero status")
      (assert-process-spawn-failed
        (process.output
          (process.command
            "/definitely_missing_typelisp_process_840"
            (process.args-empty)))
        "process missing executable")
      (with
        ([child-a
            (assert-process-child-ok
              (process.start (process-runtime-printf-command "async-a"))
              "process async start a: ")
            process.cleanup-process-child]
          [child-b
            (assert-process-child-ok
              (process.start (process-runtime-printf-command "async-b"))
              "process async start b: ")
            process.cleanup-process-child])
        (assert-process-ok
          (process.wait (&mut child-b))
          0
          "async-b"
          ""
          "process async wait b")
        (assert-process-ok
          (process.wait (&mut child-a))
          0
          "async-a"
          ""
          "process async wait a"))
      (assert-process-child-spawn-failed
        (process.start
          (process.command
            "/definitely_missing_typelisp_process_async_1847"
            (process.args-empty)))
        "process async missing executable")
      42)))

(test process-runtime-env-cstring (assert-process-runtime-env-cstring))

(test
  process-runtime-windows-msvc-env-output
  (if (string.eq (env.path-list-separator) ";")
    (assert-process-runtime-windows-msvc-env-output)
    unit))