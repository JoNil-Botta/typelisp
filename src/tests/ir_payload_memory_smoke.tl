;; #11509: IR string payloads belong to one compile. Compile sources that differ
;; only in a 24 KB literal, in one process, through both routes that lower many
;; programs per process: `test --batch` entries and runnable doctests. An entry
;; may not retain its literal.
(import compiler_backend_state as be_state)
(import compiler_driver_core as driver)
(import compiler_load)
(import doc_test)
(import stdlib.arena)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.profile)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.vector)
(import test_cli_core as tltest)
(import test_cli_core_tests as tltest_tests)
(import (vector.vector String) as cli_svec)

(define payload-smoke-warmup : i64
  4)
(define payload-smoke-measured : i64
  8)

(define (payload-smoke-literal [index : i64]) : String
  (let
    [text : String (string.int->string (+ 100000 index))]
    (for [_ (iterator.range 0 12)]
      (set! text (str_cat.str-cat (string.copy (& text)) text)))
    text))

;; The condition keeps the literal from folding away.
(define (payload-smoke-source [index : i64]) : String
  (str_cat.str-cat
    "(import stdlib.string)\n(define (text [k : i64]) : String (if (= k 0) \"\" \""
    (payload-smoke-literal index)
    "\"))\n"))

(define (payload-smoke-batch-entry
  [path : (& str)]
  [index : i64]
  [target : be_state.CompilerBackendTarget]
  [roots : (& cli_svec.Vec)]
  [invocation : (&mut tltest.TestInvocation)]) : unit
  (let
    [source : String
      (str_cat.str-cat
        "(import stdlib.test)\n"
        (payload-smoke-source index)
        "(test literal (test.assert-i64-eq (string.string-length (& (text 1))) 24576 \"length\"))\n")]
    [target-name : String
      (string.copy (cfg windows "windows-x86_64" "linux-x86_64"))]
    (io.write-file path (byte_buf.str-as-bytes (& source)))
    (unless
      (=
        (tltest.tltest-run-batch-run-path-ref
          (string.copy path)
          (& target-name)
          roots
          1
          (Scalar)
          target
          false
          invocation)
        1)
      (io.panic "ir payload memory: batch entry did not pass"))))

(define (payload-smoke-doctest
  [index : i64]
  [target : be_state.CompilerBackendTarget]
  [roots : (& cli_svec.Vec)]) : unit
  (let
    [source : String
      (str_cat.str-cat
        (payload-smoke-source index)
        "(define (main) : i64 (string.string-length (& (text 0))))\n")]
    [advisories : cli_svec.Vec (cli_svec.new)]
    (match (doc_test.doc-test-emit-runnable-assembly
      "payload.doctest.1"
      (& source)
      roots
      target
      (&mut advisories))
      [(Ok _) unit]
      [(Err message) (io.panic message)])))

;; Bytes live after the measured entries beyond the warmed-up level. Entries use
;; literals `first`, `first` + `step`, ...
(define (payload-smoke-retained
  [doctest? : bool]
  [first : i64]
  [step : i64]
  [path : (& str)]
  [target : be_state.CompilerBackendTarget]
  [roots : (& cli_svec.Vec)]
  [invocation : (&mut tltest.TestInvocation)]) : i64
  (let
    [warm-live : i64 0]
    (for [entry-index
      (iterator.range 0 (+ payload-smoke-warmup payload-smoke-measured))]
      (when
        (= entry-index payload-smoke-warmup)
        (set! warm-live (profile.alloc-live)))
      ;; Everything an entry allocates here is the caller's, not the compiler's.
      (let
        [index : i64 (+ first (* entry-index step))]
        [entry : arena.Arena (arena.make)]
        (in-arena
          entry
          (unsafe
            (if doctest?
              (payload-smoke-doctest index target roots)
              (payload-smoke-batch-entry path index target roots invocation))))
        (arena.destroy-safe! entry)))
    (- (profile.alloc-live) warm-live)))

;; Entries that repeat one literal measure what a route retains anyway.
(define (payload-smoke-route
  [doctest? : bool]
  [first : i64]
  [path : (& str)]
  [target : be_state.CompilerBackendTarget]
  [roots : (& cli_svec.Vec)]
  [invocation : (&mut tltest.TestInvocation)]) : unit
  (let
    [repeated : i64
      (payload-smoke-retained doctest? first 0 path target roots invocation)]
    [distinct : i64
      (payload-smoke-retained
        doctest?
        (+ first 1)
        1
        path
        target
        roots
        invocation)]
    (when
      (> (- distinct repeated) 16384)
      (io.panic
        (str_cat.str-cat
          (if doctest?
            "ir payload memory: doctests"
            "ir payload memory: batch entries")
          " retained "
          (string.int->string distinct)
          " bytes over distinct literals, "
          (string.int->string repeated)
          " over a repeated one")))))

(define (payload-smoke-measure [path : (& str)]) : i64
  (let
    [target : be_state.CompilerBackendTarget
      (cfg
        windows
        be_state.CompilerBackendTarget.Windows
        be_state.CompilerBackendTarget.Linux)]
    [roots : cli_svec.Vec (tltest_tests.tltest-roots-for-self-test)]
    [invocation : tltest.TestInvocation (tltest.tltest-invocation)]
    (compiler_load.compiler-load-session-cache-enable!)
    (compiler_load.compiler-load-session-program-cache-disable!)
    (driver.compiler-driver-reset-file-state!)
    (payload-smoke-route false 0 path target (& roots) (&mut invocation))
    (payload-smoke-route true 100 path target (& roots) (&mut invocation))
    42))

;; The batch runner prints one report per entry, including the unique temp
;; path. Check both streams outside the process that measures live bytes.
(define (payload-smoke-reports? [stream : (& str)] [report : (& str)]) : bool
  (let
    [count : i64 (* 2 (+ payload-smoke-warmup payload-smoke-measured))]
    [size : i64 (string.string-length report)]
    (and
      (= (string.string-length stream) (* count size))
      (all? [i (iterator.range 0 count)]
        (string.is-string-prefix-at stream report (* i size))))))

(define (payload-smoke-check [path : (& str)]) : unit
  (match (process.output
    (process.command
      (io.arg 0)
      (process.args-cons "--measure" (process.args-single (string.copy path)))))
    [(ErrProcessOutput error) (io.panic (process.error-message error))]
    [(OkProcessOutput output)
      (unless
        (and
          (= output.status 42)
          (payload-smoke-reports?
            (& output.stdout)
            (& (str_cat.str-cat "TypeLisp test file: " path " (1 test(s))\n")))
          (payload-smoke-reports?
            (& output.stderr)
            (&
              (str_cat.str-cat
                "test literal "
                path
                ":4\nok literal\n"
                "TypeLisp tests: 1 passed; 0 failed; 0 ignored; 0 slow-skipped; 1 total\n"
                "TypeLisp test outcomes: 0 expected-failed; 0 timed-out; 0 not-run\n"))))
        (io.print-error (& output.stdout))
        (io.print-error (& output.stderr))
        (io.panic "ir payload memory: unexpected measurement result"))]))

(define (main) : i64
  (when
    (and (= (io.arg-count) 3) (string.eq (io.arg 1) "--measure"))
    (return (payload-smoke-measure (& (io.arg 2)))))
  (match (fs.try-create-temp-dir "typelisp-ir-payload-memory")
    [(OkIoString dir)
      (let
        [path : String (fs.path-join (& dir) "literal.tl")]
        (payload-smoke-check (& path))
        (unless
          (and
            (= (fs.remove-file-status (& path)) 0)
            (= (fs.remove-dir-status (& dir)) 0))
          (io.panic "ir payload memory: cleanup failed")))]
    [(ErrIoString error) (io.panic (io.error-message error))])
  42)