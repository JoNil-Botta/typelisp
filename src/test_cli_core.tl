(import cli_event_core as events)
(import package_profile_core as pkg_profile)

;; test_cli_core.tl - Selfhost test command logic.
;;
;; Discovers source-owned `(test name body...)` declarations through the
;; selfhost loader, lowers them into private unit-returning functions plus a
;; generated `main`, then assembles, links, and runs that generated harness
;; directly. Imported files provide runtime declarations but do not contribute
;; their own tests to this source's harness. Normal compile paths ignore
;; `AstDecl.Test`.
(import stdlib.clone as clone_gen)
(import compiler_backend_program_facts as be_facts)
(import compiler_backend_state as be_state)
(import stdlib.iterator)
(import stdlib.arena)
(import stdlib.byte_buf)
(import stdlib.byte_buf_core as buf)
(import stdlib.string_utf8 as utf8)
(import stdlib.cpu)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.process)
(import stdlib.process_harness as harness)
(import stdlib.process_harness_record as harness_record)
(import stdlib.random)
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as tltest_name_map)
(import stdlib.vector)
(import (vector.vector String) as cli_svec)
(import cli_option_core as cli_option)
(import compiler_ir_types as ir)
(import compiler_target_cfg_core as target_cfg)
(import build_run_core)
(import package_dep_core)
(import compiler_ast_types as ast)
(import compiler_builtin_ids as cbi)
(import compiler_parse_core as parser)
(import compiler_check_core)
(import compiler_diagnostic as cdiag)
(import compiler_driver_core as driver)
(import tli_cli_core as tli_cli)
(import compiler_intern as ci)
(import compiler_intern_state as cis)
(import compiler_cfg_core as cfg_core)
(import compiler_load)
(import compiler_dependency_tlci)
(import compiler_lower as lower)
(import package_source_core)
(import compiler_profile_state as profile_state)
(import compiler_symbols as csym)
(import compiler_typecheck_api)
(import compiler_typecheck_core as tc_core)
(import compiler_regalloc as regalloc)
(import stdlib.string)
(import stdlib.time)
(import stdlib.thread)
(import source_text_core as source_text)
(import stdlib.str_cat_runtime as str_cat)
(import sym_i64_env)

(include-str tltest-protocol-source "../stdlib/process_harness_record.tl")
(include-str tltest-child-source "test_harness_child.tl")

(defenum TestMode
  (Run)
  (Check))

(defenum TestConfig
  (File String String be_state.CompilerBackendMode cli_svec.Vec i64 TestMode)
  (Batch
    cli_svec.Vec
    String
    be_state.CompilerBackendMode
    cli_svec.Vec
    i64
    TestMode)
  (Package String bool cli_option.CliCompileOptions TestMode))

(defenum ResultTestConfig
  (:must-use)
  (Ok TestConfig)
  (Err String)
  (ReadError String))

(defenum TestMaybeString
  (No)
  (Some String))

(defenum ResultTestBatchPaths
  (:must-use)
  (Ok cli_svec.Vec)
  (Err String))

(defenum ResultTestSeed
  (:must-use)
  (Ok u64)
  (Err String))

(defenum InlineTestSelection
  (Run)
  (Ignored String)
  (SlowSkipped))

(clone_gen.gen-clone InlineTestSelection)

(defenum InlineTest
  (Case
    String
    String
    i64
    i64
    i64
    i64
    String
    i64
    i64
    InlineTestSelection
    i64
    String))

(clone_gen.gen-clone InlineTest)

(defenum InlineCollect
  (Collect ast.AstDeclList ast.AstDeclPathList (__tl_dyn-array InlineTest)))

(defenum InlineHarness
  (Harness ast.AstProgram ast.AstDeclPathList i64 (__tl_dyn-array InlineTest)))

(defenum InlineRuntimeDecls
  (Decls ast.AstDeclList ast.AstDeclPathList))

(defenum ResultTestPackageTotals
  (:must-use)
  (Ok i64 i64)
  (Failed i64 i64 i64)
  (Err i64))

(defenum ResultTestFileCheck
  (:must-use)
  (Ok i64)
  (Failed i64)
  (Err i64))

(define tltest-failed-count-offset : i64
  1000000000)

(defstruct TestToolSettings
  (prefix-cache-stats bool)
  (combined bool)
  (list-only bool)
  (name-filter-set bool)
  (name-filter String)
  (name-exact-set bool)
  (name-exact String)
  (include-ignored bool)
  (include-slow bool)
  (shuffle bool)
  (seed-set bool)
  (seed u64))

;; What `build` links for a package beside its own code, resolved in the test
;; context: the package's and its dependencies' archives and native `(link ...)`
;; inputs (#9744). The command layer owns that resolution, so it hands
;; `tltest-run-from` a provider; a provider reports its own failure.
(defenum ResultTlTestPackageLinkInputs
  (:must-use)
  (Ok build_run_core.SourceToolLinkInputs)
  (Failed))

(define (tltest-package-link-inputs-none
  [_paths : cli_option.CompilerInvocationPaths]
  [_manifest-path : String]
  [_manifest : compiler_load.CompilerPkgManifest]
  [_profile : pkg_profile.PackageProfile]
  [_target : be_state.CompilerBackendTarget])
  (:cold) : ResultTlTestPackageLinkInputs
  (ResultTlTestPackageLinkInputs.Ok
    (build_run_core.source-tool-link-inputs-empty)))

(defstruct TestCompilerInputs
  (cfgs cli_svec.Vec)
  (debug bool)
  (graph-cfgs cli_svec.Vec)
  (graph-roots cli_svec.Vec)
  (graph-debug bool)
  (paths cli_option.CompilerInvocationPaths)
  (package-link-provider
    (->
      cli_option.CompilerInvocationPaths
      String
      compiler_load.CompilerPkgManifest
      pkg_profile.PackageProfile
      be_state.CompilerBackendTarget
      ResultTlTestPackageLinkInputs))
  (package-link-inputs build_run_core.SourceToolLinkInputs))

(defenum TestOutputPolicy
  (Failures)
  (All)
  (None))

(defstruct TestExecutionSettings
  (isolation-set bool)
  (in-process bool)
  (timeout-ms i64)
  (suite-timeout-ms i64)
  (suite-start-ms i64)
  (output-policy-set bool)
  (output-policy TestOutputPolicy)
  (fail-fast bool)
  (halted bool)
  ;; Zero is omitted, -1 is auto, positive values are explicit.
  (jobs i64)
  (jobs-verbose bool)
  ;; Empty when no JUnit report was requested.
  (junit String))

(defstruct TlTestStageLimits
  (executables i64)
  (bytes i64)
  (auto-jobs i64))

(defstruct TlTestStagedGroup
  (artifact i64)
  (source String)
  (file-token i64)
  (integration bool)
  (tests (__tl_dyn-array InlineTest)))

(defstruct TlTestStaging
  (active bool)
  (owner arena.Arena)
  (limits TlTestStageLimits)
  (bytes i64)
  (target be_state.CompilerBackendTarget)
  (files (__tl_dyn-array build_run_core.SourceToolTempFiles))
  (groups (__tl_dyn-array TlTestStagedGroup)))

(defstruct TestInvocation
  (tool TestToolSettings)
  (compiler TestCompilerInputs)
  (execution TestExecutionSettings)
  (staging TlTestStaging))

(define (tltest-invocation-with-paths
  [paths : cli_option.CompilerInvocationPaths]) : TestInvocation
  (TestInvocation
    (TestToolSettings
      false
      false
      false
      false
      ""
      false
      ""
      false
      false
      false
      false
      (cast 0 : u64))
    (TestCompilerInputs
      (cli_svec.new)
      false
      (cli_svec.new)
      (cli_svec.new)
      false
      paths
      tltest-package-link-inputs-none
      (build_run_core.source-tool-link-inputs-empty))
    (TestExecutionSettings
      false
      false
      0
      0
      0
      false
      Failures
      false
      false
      0
      false
      "")
    (TlTestStaging
      false
      (arena.current)
      (TlTestStageLimits 0 0 1)
      0
      (Linux)
      (__tl_make-array build_run_core.SourceToolTempFiles 0)
      (__tl_make-array TlTestStagedGroup 0))))

(define (tltest-invocation) : TestInvocation
  (tltest-invocation-with-paths (cli_option.compiler-invocation-paths)))

(define (tltest-selection-set? [invocation : (& TestInvocation)])
  (:cold) : bool
  (or invocation.tool.name-filter-set invocation.tool.name-exact-set))

(define (tltest-seed-digit? [c : char])
  (:cold) : bool
  (and (>= c '0') (<= c '9')))

(define (tltest-parse-seed [text : String])
  (:cold) : ResultTestSeed
  (let
    [count : i64 (string.string-length text)]
    [index : i64 0]
    [value : u64 (cast 0 : u64)]
    [max-value : u64 (bit-not (cast 0 : u64))]
    [ok : bool (> count 0)]
    (while (and ok (< index count))
      (let
        [c : char (string.string-ref text index)]
        (if (tltest-seed-digit? c)
          (let
            [digit : u64 (cast (- (cast c : i64) (cast '0' : i64)) : u64)]
            (if (> value (/ (- max-value digit) (cast 10 : u64)))
              (set! ok false)
              (set! value (+ (* value (cast 10 : u64)) digit))))
          (set! ok false)))
      (+= index 1))
    (if ok
      (Ok value)
      (Err "test: --seed expects an unsigned 64-bit decimal integer"))))

(define tltest-max-jobs : i64
  64)

(define (tltest-parse-jobs [value : (& str)]) : i64
  (if (string.eq value "auto")
    -1
    (let
      [jobs : i64 (parser.parse-positive-test-timeout-ms value)]
      (if (<= jobs tltest-max-jobs)
        jobs
        0))))

(define (tltest-execution-option!
  [settings : (&mut TestExecutionSettings)]
  [args : (&mut cli_option.CliArgs)])
  (:cold) : bool
  (cond
    [(string.eq args.name "--isolation")
      (let
        [value : String (cli_option.cli-args-value args)]
        (cond
          [settings.isolation-set
            (cli_option.cli-args-fail! args "test: duplicate --isolation")]
          [(or (string.eq value "process") (string.eq value "in-process"))
            (set! settings.isolation-set true)
            (set! settings.in-process (string.eq value "in-process"))]
          [else
            (cli_option.cli-args-fail!
              args
              "test: --isolation expects process or in-process")]))
      true]
    [(or
      (string.eq args.name "--timeout-ms")
      (string.eq args.name "--suite-timeout-ms"))
      (let
        [suite? : bool (string.eq args.name "--suite-timeout-ms")]
        [milliseconds : i64
          (parser.parse-positive-test-timeout-ms
            (cli_option.cli-args-value args))]
        (cond
          [(= milliseconds 0)
            (cli_option.cli-args-fail!
              args
              "test: timeout must be a positive signed 64-bit integer")]
          [(if suite?
              (> settings.suite-timeout-ms 0)
              (> settings.timeout-ms 0))
            (cli_option.cli-args-fail! args "test: duplicate timeout option")]
          [suite? (set! settings.suite-timeout-ms milliseconds)]
          [else (set! settings.timeout-ms milliseconds)]))
      true]
    [(string.eq args.name "--show-output")
      (let
        [value : String (cli_option.cli-args-value args)]
        (cond
          [settings.output-policy-set
            (cli_option.cli-args-fail! args "test: duplicate --show-output")]
          [(string.eq value "failures") (set! settings.output-policy Failures)]
          [(string.eq value "all") (set! settings.output-policy All)]
          [(string.eq value "none") (set! settings.output-policy None)]
          [else
            (cli_option.cli-args-fail!
              args
              "test: --show-output expects failures, all, or none")])
        (set! settings.output-policy-set true))
      true]
    [(string.eq args.name "--fail-fast")
      (if settings.fail-fast
        (cli_option.cli-args-fail! args "test: duplicate --fail-fast")
        (set! settings.fail-fast true))
      true]
    [(string.eq args.name "--jobs")
      (let
        [jobs : i64 (tltest-parse-jobs (cli_option.cli-args-value args))]
        (cond
          [(!= settings.jobs 0)
            (cli_option.cli-args-fail! args "test: duplicate --jobs")]
          [(= jobs 0)
            (cli_option.cli-args-fail!
              args
              "test: --jobs expects auto or an integer from 1 to 64")]
          [else (set! settings.jobs jobs)]))
      true]
    [(string.eq args.name "--verbose")
      (set! settings.jobs-verbose true)
      true]
    [(string.eq args.name "--junit")
      (let
        [path : String (cli_option.cli-args-value args)]
        (cond
          [(> (string.string-length (& settings.junit)) 0)
            (cli_option.cli-args-fail! args "test: duplicate --junit")]
          [(= (string.string-length (& path)) 0)
            (cli_option.cli-args-fail! args "test: --junit expects a file path")]
          [else (set! settings.junit path)]))
      true]
    [else false]))

(define (tltest-u64-decimal [value : u64])
  (:cold) : String
  (let
    [digits : (__tl_dyn-array u8) (__tl_make-array u8 20)]
    [cursor : u64 value]
    [start : i64 20]
    [done : bool false]
    (while (not done)
      (let
        [digit : u64 (% cursor (cast 10 : u64))]
        (-= start 1)
        (set! (array-ref digits start) (cast (+ digit (cast 48 : u64)) : u8))
        (set! cursor (/ cursor (cast 10 : u64)))
        (if (= cursor (cast 0 : u64))
          (set! done true)
          unit)))
    (unsafe
      (string-from-bytes
        (ptr-offset (ptr-cast (__tl_array-data digits) : (Ptr u8)) start)
        (- 20 start)))))

;; The generated harness is built after parsing, so its private helper/local
;; identities must not enter the source-symbol hash table. Cache one opaque id
;; per active intern pool and rebuild after file-state reset/state install.
(define tltest-synthetic-id-generation : i64
  -1)
(define tltest-synthetic-id-table-id : i64
  -1)
(define tltest-print-error-id-cache : i64
  -1)
(define tltest-write-id-cache : i64
  -1)
(define tltest-get-std-handle-id-cache : i64
  -1)
(define tltest-write-file-id-cache : i64
  -1)
(define tltest-fd-id-cache : i64
  -1)
(define tltest-buf-id-cache : i64
  -1)
(define tltest-handle-id-cache : i64
  -1)
(define tltest-ok-id-cache : i64
  -1)
(define tltest-text-id-cache : i64
  -1)
(define tltest-runtime-import-alias-id-cache : i64
  -1)
(define tltest-expr-var-id-cache : i64
  -1)
(define tltest-expr-set-var-id-cache : i64
  -1)

(define (tltest-synthetic-ids-current?)
  (:cold) : bool
  (and
    (= tltest-synthetic-id-generation (ci.intern-generation))
    (= tltest-synthetic-id-table-id (ci.intern-active-table-id))))

(define (tltest-synthetic-ids-refresh!)
  (:cold) : unit
  (cbi.compiler-builtin-refresh!)
  (unless
    (tltest-synthetic-ids-current?)
    (set!
      tltest-print-error-id-cache
      (ci.intern-generated-name "__tl_test_print_error"))
    (set! tltest-write-id-cache (ci.intern-generated-name "__tl_test_write"))
    (set!
      tltest-get-std-handle-id-cache
      (ci.intern-generated-name "__tl_test_get_std_handle"))
    (set!
      tltest-write-file-id-cache
      (ci.intern-generated-name "__tl_test_write_file"))
    (set! tltest-fd-id-cache (ci.intern-generated-name "fd"))
    (set! tltest-buf-id-cache (ci.intern-generated-name "buf"))
    (set! tltest-handle-id-cache (ci.intern-generated-name "handle"))
    (set! tltest-ok-id-cache (ci.intern-generated-name "ok"))
    (set! tltest-text-id-cache (ci.intern-generated-name "text"))
    (set!
      tltest-runtime-import-alias-id-cache
      (ci.intern-generated-name "__tl_test_runtime"))
    (set! tltest-expr-var-id-cache (ci.intern "expr-var"))
    (set! tltest-expr-set-var-id-cache (ci.intern "expr-set-var"))
    (set! tltest-synthetic-id-generation (ci.intern-generation))
    (set! tltest-synthetic-id-table-id (ci.intern-active-table-id))))

(define (tltest-main-id)
  (:cold) : i64
  (cbi.compiler-builtin-refresh!)
  cbi.compiler-builtin-id-fix-main)

(define (tltest-empty-name-id)
  (:cold) : i64
  (cbi.compiler-builtin-refresh!)
  cbi.compiler-builtin-id-fix-empty)

(define (tltest-n-id)
  (:cold) : i64
  (cbi.compiler-builtin-refresh!)
  cbi.compiler-builtin-id-fix-n)

(define (tltest-print-error-id)
  (:cold) : i64
  (tltest-synthetic-ids-refresh!)
  tltest-print-error-id-cache)

(define (tltest-write-id)
  (:cold) : i64
  (tltest-synthetic-ids-refresh!)
  tltest-write-id-cache)

(define (tltest-get-std-handle-id)
  (:cold) : i64
  (tltest-synthetic-ids-refresh!)
  tltest-get-std-handle-id-cache)

(define (tltest-write-file-id)
  (:cold) : i64
  (tltest-synthetic-ids-refresh!)
  tltest-write-file-id-cache)

(define (tltest-fd-id)
  (:cold) : i64
  (tltest-synthetic-ids-refresh!)
  tltest-fd-id-cache)

(define (tltest-buf-id)
  (:cold) : i64
  (tltest-synthetic-ids-refresh!)
  tltest-buf-id-cache)

(define (tltest-handle-id)
  (:cold) : i64
  (tltest-synthetic-ids-refresh!)
  tltest-handle-id-cache)

(define (tltest-ok-id)
  (:cold) : i64
  (tltest-synthetic-ids-refresh!)
  tltest-ok-id-cache)

(define (tltest-text-id)
  (:cold) : i64
  (tltest-synthetic-ids-refresh!)
  tltest-text-id-cache)

(define (tltest-runtime-suite-begin-id)
  (:cold) : i64
  (ci.intern "runtime-test-suite-begin!"))

(define (tltest-runtime-suite-output-id)
  (:cold) : i64
  (ci.intern "runtime-test-suite-begin-with-output!"))

(define (tltest-runtime-case-begin-id)
  (:cold) : i64
  (ci.intern "runtime-test-case-begin!"))

(define (tltest-runtime-case-finish-id)
  (:cold) : i64
  (ci.intern "runtime-test-case-finish!"))

(define (tltest-runtime-suite-finish-id)
  (:cold) : i64
  (ci.intern "runtime-test-suite-finish-with-skips"))

(define (tltest-runtime-import-alias-id)
  (:cold) : i64
  (tltest-synthetic-ids-refresh!)
  tltest-runtime-import-alias-id-cache)

(define (tltest-runtime-call-id [leaf-id : i64])
  (:cold) : i64
  (cbi.compiler-builtin-refresh!)
  (ci.intern-generated-canonical-qualified-name
    (tc_core.tc-hygiene-global-context-name
      (ci.intern-str cbi.compiler-builtin-id-runtime-module)
      (ci.intern-str leaf-id))
    cbi.compiler-builtin-id-runtime-module
    leaf-id))

(define (tltest-batch-paths-from-text-from
  [text : (& text str)]
  [start : i64]
  [n : i64]
  [paths : cli_svec.Vec])
  (:cold) : cli_svec.Vec
  (if (>= start n)
    paths
    (let
      [line-end : i64 (source_text.line-end text start)]
      [next-start : i64 (source_text.next-line-start text line-end)]
      (if (= start line-end)
        (tltest-batch-paths-from-text-from text next-start n paths)
        (tltest-batch-paths-from-text-from
          text
          next-start
          n
          (let
            [next-paths : cli_svec.Vec paths]
            (cli_svec.push-ref!
              (&mut next-paths)
              (string.substring text start (- line-end start)))
            next-paths))))))

(define (tltest-batch-paths-from-text [text : String])
  (:cold) : cli_svec.Vec
  (tltest-batch-paths-from-text-from
    text
    0
    (string.string-length text)
    (cli_svec.new)))

(define (tltest-batch-paths [list-path : String])
  (:cold) : ResultTestBatchPaths
  (match (io.try-read-file (& list-path))
    [(OkIoBytes contents)
      (Ok (tltest-batch-paths-from-text (byte_buf.to-string contents)))]
    [(ErrIoBytes error)
      (Err
        (str_cat.str-cat
          "test: failed to read --batch list file: "
          (io.error-message error)))]))

(define (tltest-combined-config-error
  [combined : bool]
  [has-batch : bool]
  [list-only : bool]
  [test-mode : TestMode])
  (:cold) : TestMaybeString
  (if (not combined)
    (No)
    (cond
      [(not has-batch) (Some "test: --combined requires --batch")]
      [list-only (Some "test: --combined cannot be combined with --list")]
      [(tltest-check-mode? test-mode)
        (Some "test: --combined cannot be combined with --check")]
      [else (No)])))

(define (tltest-config-finish
  [source : String]
  [has-source : bool]
  [manifest-path : String]
  [has-manifest : bool]
  [options : cli_option.CliCompileOptions]
  [test-mode : TestMode]
  [batch-list : TestMaybeString]
  [invocation : (& TestInvocation)])
  (:cold) : ResultTestConfig
  (when
    (and invocation.tool.seed-set (not invocation.tool.shuffle))
    (return (Err "test: --seed requires --shuffle")))
  (let
    [has-batch : bool
      (match (& batch-list)
        [(Some _) true]
        [(No) false])]
    (when
      (and (not has-batch) invocation.tool.prefix-cache-stats)
      (return (Err "test: --prefix-cache-stats requires --batch")))
    (match (tltest-combined-config-error
      invocation.tool.combined
      has-batch
      invocation.tool.list-only
      test-mode)
      [(Some message) (return (Err message))]
      [(No) unit])
    (let
      [paths : cli_svec.Vec
        (match batch-list
          [(No)
            (unless
              has-source
              (return
                (Ok (Package manifest-path has-manifest options test-mode))))
            (when
              has-manifest
              (return
                (Err "test: cannot combine source path with --manifest-path")))
            (cli_svec.new)]
          [(Some list-path)
            (when
              (and invocation.tool.list-only invocation.tool.prefix-cache-stats)
              (return
                (Err
                  "test: --prefix-cache-stats cannot be combined with --list")))
            (when
              has-manifest
              (return (Err "test: cannot combine --batch with --manifest-path")))
            (when
              has-source
              (return (Err "test: cannot combine input paths with --batch")))
            (match (tltest-batch-paths list-path)
              [(Err message) (return (ReadError message))]
              [(Ok paths)
                (when
                  (cli_svec.is-empty? (& paths))
                  (return (Err "test: --batch list is empty")))
                paths])])]
      [resolved : compiler_load.ResolvedCompilerConfig
        (compiler_load.compiler-resolve-source-config (& options))]
      [values : compiler_load.ResolvedCompilerValues resolved.values]
      [target : String (cli_option.cli-option-target-name values.target)]
      [mode : be_state.CompilerBackendMode
        (build_run_core.source-tool-backend-mode values.backend-mode)]
      (Ok
        (if has-batch
          (Batch
            paths
            target
            mode
            resolved.stdlib-bindings
            values.opt-level
            test-mode)
          (let
            [roots : cli_svec.Vec
              (tltest-source-roots (& source) resolved.stdlib-bindings)]
            (File source target mode roots values.opt-level test-mode)))))))

;; Testing a module of the implicit prelude reads the prelude from that file
;; rather than the test-blanked embedded copy (#8813).
(define (tltest-source-roots [source : (& source str)] [roots : cli_svec.Vec])
  (:cold) : cli_svec.Vec
  (compiler_load.compiler-load-roots-with-implicit-prelude-source source roots))

(define (tltest-check-mode? [mode : TestMode])
  (:cold) : bool
  (match mode
    [(Check) true]
    [(Run) false]))

;; Parse the `test` config from arguments starting at `start` (the index of the
;; first argument after any subcommand name). `count` is `(arg-count)`.
(define (tltest-cli-options)
  (:cold) : String
  (str_cat.str-cat
    "--stdlib-root <dir> --max-errors <n> --cfg <name> --target <target> --debug|-g|--backtrace --opt-level <0|1|2|s> -Os
     --check --list --filter <substring> --exact <name> --include-ignored
     --include-slow --shuffle --seed <u64> --backend-mode <mode>
     --manifest-path <file> --batch <file> --combined --prefix-cache-stats
     --isolation <mode> --timeout-ms <ms> --suite-timeout-ms <ms> --show-output <policy> --fail-fast --jobs <auto|N> --verbose --junit <path> "
    (cli_option.cli-package-options)
    (tli_cli.tli-sysroot-cli-options)))

(define (tltest-config-from
  [start : i64]
  [count : i64]
  [invocation : (&mut TestInvocation)])
  (:cold) : ResultTestConfig
  (let
    [options : cli_option.CliCompileOptions
      (cli_option.cli-compile-options-with-paths
        (cli_option.clone-compiler-invocation-paths
          (& invocation.compiler.paths)))]
    [args : cli_option.CliArgs
      (cli_option.cli-args "test" (tltest-cli-options) start count)]
    [source : String ""]
    [has-source : bool false]
    [manifest-path : String ""]
    [has-manifest : bool false]
    [test-mode : TestMode Run]
    [batch-list : TestMaybeString (No)]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(tli_cli.tli-sysroot-option! (&mut options.paths.sysroot) (&mut args))
          unit]
        [(cli_option.cli-package-option! (&mut options) (&mut args)) unit]
        [(cli_option.cli-compile-option! (&mut options) (&mut args)) unit]
        [(tltest-execution-option! (&mut invocation.execution) (&mut args))
          unit]
        [(string.eq args.name "--check")
          (if invocation.tool.list-only
            (cli_option.cli-args-fail!
              (&mut args)
              "test: cannot combine --check with --list")
            (set! test-mode Check))]
        [(string.eq args.name "--list")
          (cond
            [invocation.tool.list-only
              (cli_option.cli-args-fail! (&mut args) "test: duplicate --list")]
            [(tltest-check-mode? test-mode)
              (cli_option.cli-args-fail!
                (&mut args)
                "test: cannot combine --check with --list")]
            [else (set! invocation.tool.list-only true)])]
        [(or (string.eq args.name "--filter") (string.eq args.name "--exact"))
          (let
            [value : String (cli_option.cli-args-value (& args))]
            (cond
              [(tltest-selection-set? invocation)
                (cli_option.cli-args-fail!
                  (&mut args)
                  "test: --filter and --exact are mutually exclusive and may appear only once")]
              [(string.eq args.name "--filter")
                (if (= (string.string-length value) 0)
                  (cli_option.cli-args-fail!
                    (&mut args)
                    "test: --filter requires a non-empty value")
                  (begin
                    (set! invocation.tool.name-filter-set true)
                    (set! invocation.tool.name-filter value)))]
              [(= (string.string-length value) 0)
                (cli_option.cli-args-fail!
                  (&mut args)
                  "test: --exact requires a non-empty value")]
              [else
                (set! invocation.tool.name-exact-set true)
                (set! invocation.tool.name-exact value)]))]
        [(string.eq args.name "--include-ignored")
          (if invocation.tool.include-ignored
            (cli_option.cli-args-fail!
              (&mut args)
              "test: duplicate --include-ignored")
            (set! invocation.tool.include-ignored true))]
        [(string.eq args.name "--include-slow")
          (if invocation.tool.include-slow
            (cli_option.cli-args-fail!
              (&mut args)
              "test: duplicate --include-slow")
            (set! invocation.tool.include-slow true))]
        [(string.eq args.name "--shuffle")
          (if invocation.tool.shuffle
            (cli_option.cli-args-fail! (&mut args) "test: duplicate --shuffle")
            (set! invocation.tool.shuffle true))]
        [(string.eq args.name "--seed")
          (if invocation.tool.seed-set
            (cli_option.cli-args-fail! (&mut args) "test: duplicate --seed")
            (match (tltest-parse-seed (cli_option.cli-args-value (& args)))
              [(Err message) (cli_option.cli-args-fail! (&mut args) message)]
              [(Ok seed)
                (set! invocation.tool.seed-set true)
                (set! invocation.tool.seed seed)]))]
        [(string.eq args.name "--manifest-path")
          (if has-manifest
            (cli_option.cli-args-fail!
              (&mut args)
              "test: duplicate --manifest-path")
            (begin
              (set! manifest-path (cli_option.cli-args-value (& args)))
              (set! has-manifest true)))]
        [(string.eq args.name "--batch")
          (match batch-list
            [(Some _)
              (cli_option.cli-args-fail! (&mut args) "test: duplicate --batch")]
            [(No) (set! batch-list (Some (cli_option.cli-args-value (& args))))])]
        [(string.eq args.name "--combined")
          (if invocation.tool.combined
            (cli_option.cli-args-fail! (&mut args) "test: duplicate --combined")
            (set! invocation.tool.combined true))]
        [(string.eq args.name "--prefix-cache-stats")
          (set! invocation.tool.prefix-cache-stats true)]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg! (&mut args) "test: unknown flag ")]
        [has-source
          (cli_option.cli-args-fail!
            (&mut args)
            "test: accepts only one source file")]
        [else
          (set! source (string.copy (& args.arg)))
          (set! has-source true)]))
    (set! invocation.compiler.cfgs (cli_svec.clone-vec (& options.cfgs)))
    (set!
      invocation.compiler.paths
      (cli_option.clone-compiler-invocation-paths (& options.paths)))
    (set! invocation.compiler.debug options.debug)
    (when
      (and
        (not args.failed)
        (cli_option.cli-package-mode-options? (& options))
        (or
          has-source
          (match (& batch-list)
            [(Some _) true]
            [_ false])))
      (return (Err (string.copy (& cli_option.cli-package-mode-error)))))
    (when
      (or
        has-source
        (match (& batch-list)
          [(Some _) true]
          [(No) false]))
      (cli_option.cli-option-validate-target-cfg! (&mut args) (& options) false))
    (driver.compiler-driver-use-error-limit! options.paths.max-errors)
    (when
      (and
        invocation.execution.in-process
        (> invocation.execution.timeout-ms 0))
      (cli_option.cli-args-fail!
        (&mut args)
        "test: --timeout-ms requires process isolation"))
    (when
      (and
        (!= invocation.execution.jobs 0)
        (or invocation.tool.list-only (tltest-check-mode? test-mode)))
      (cli_option.cli-args-fail!
        (&mut args)
        "test: --jobs cannot be combined with --check or --list"))
    (if args.failed
      (Err args.error)
      (tltest-config-finish
        source
        has-source
        manifest-path
        has-manifest
        options
        test-mode
        batch-list
        invocation))))

(define (tltest-main-decl? [decl : (& ast.AstDecl)])
  (:cold) : bool
  (match decl
    [(or (Def _ name _ _) (DefFn _ name _ _ _ _)) (= name (tltest-main-id))]
    [(Unsafe inner-box) (tltest-main-decl? inner-box)]
    [_ false]))

(define (tltest-private-name [idx : i64])
  (:cold) : String
  (str_cat.str-cat "__tl_inline_test_" (string.int->string idx)))

(define (tltest-private-call-id [module-id : i64] [private-id : i64])
  (:cold) : i64
  (if (= module-id (tltest-empty-name-id))
    private-id
    (ci.intern-generated-canonical-qualified-name
      (tc_core.tc-hygiene-global-context-name
        (ci.intern-syntax-name-text-or module-id "<structural-module>")
        (ci.intern-str private-id))
      module-id
      private-id)))

(define (tltest-owned-test-path?
  [target-path : (& target-path str)]
  [decl-path : (& decl-path str)])
  (:cold) : bool
  (string.eq target-path (compiler_load.compiler-load-normalize-path decl-path)))

(define (tltest-test-name-selected?
  [name : String]
  [invocation : (& TestInvocation)])
  (:cold) : bool
  (if invocation.tool.name-exact-set
    (string.eq name invocation.tool.name-exact)
    (if invocation.tool.name-filter-set
      (string.contains (& name) (& invocation.tool.name-filter))
      true)))

(define (tltest-test-selection
  [metadata : (& ast.AstTestMetadata)]
  [invocation : (& TestInvocation)])
  (:cold) : InlineTestSelection
  (let
    [skip-slow? : bool
      (and
        (ast.ast-test-metadata-slow? metadata)
        (not invocation.tool.include-slow))]
    (match (ast.ast-test-metadata-ignore-reason metadata)
      [(Some reason)
        (if invocation.tool.include-ignored
          (if skip-slow?
            SlowSkipped
            Run)
          (Ignored reason))]
      [(No)
        (if skip-slow?
          SlowSkipped
          Run)])))

(define (tltest-xorshift64-next [value : u64])
  (:cold) : u64
  ;; xorshift64 (Marsaglia): the all-zero state is replaced by one documented
  ;; constant, then three fixed xor/shift steps produce a portable next state.
  (let
    [seeded : u64
      (if (= value (cast 0 : u64))
        (cast 88172645463325252 : u64)
        value)]
    [x1 : u64 (bit-xor seeded (shl seeded 13))]
    [x2 : u64 (bit-xor x1 (shr x1 7))]
    (bit-xor x2 (shl x2 17))))

(define (tltest-shuffle-initial-state [seed : u64])
  (:cold) : u64
  ;; Keep replay independent of absolute paths and host path separators.
  (bit-xor seed (cast 1469598103934665603 : u64)))

(define (tltest-shuffle-tests!
  [tests : (&mut tests (__tl_dyn-array InlineTest))]
  [invocation : (& TestInvocation)])
  (:cold) : unit
  (if invocation.tool.shuffle
    (let
      [state : u64 (tltest-shuffle-initial-state invocation.tool.seed)]
      [index : i64 (- (array-length tests) 1)]
      (while (> index 0)
        (let
          [next-state : u64 (tltest-xorshift64-next state)]
          [other : i64 (cast (% next-state (cast (+ index 1) : u64)) : i64)]
          (set! state next-state)
          (if (= index other)
            unit
            (let
              [saved : InlineTest
                (clone-inline-test (& (array-ref tests index)))]
              (set!
                (array-ref tests index)
                (clone-inline-test (& (array-ref tests other))))
              (set! (array-ref tests other) saved)))
          (-= index 1))))
    unit))

(define (tltest-shuffle-string-vec!
  [items : (&mut items cli_svec.Vec)]
  [invocation : (& TestInvocation)])
  (:cold) : unit
  (if invocation.tool.shuffle
    (let
      [state : u64 (tltest-shuffle-initial-state invocation.tool.seed)]
      [index : i64 (- (cli_svec.len items) 1)]
      (while (> index 0)
        (let
          [next-state : u64 (tltest-xorshift64-next state)]
          [other : i64 (cast (% next-state (cast (+ index 1) : u64)) : i64)]
          [saved : String (string.copy (& (cli_svec.get items index "")))]
          (set! state next-state)
          (cli_svec.set-ref!
            items
            index
            (string.copy (& (cli_svec.get items other ""))))
          (cli_svec.set-ref! items other saved)
          (-= index 1))))
    unit))

(define (tltest-collect-targets
  [source : (& str)]
  [target-map : (& tltest_name_map.Map)]
  [cwd : (& str)]
  [combined? : bool]
  [decls : (& ast.AstDeclList)]
  [paths : (& ast.AstDeclPathList)]
  [invocation : (& TestInvocation)])
  (:cold) : InlineCombinedCollect
  (let
    [runtime-decls : ast.AstDeclList (ast.ast-decl-list-new)]
    [runtime-paths : ast.AstDeclPathList (ast.ast-decl-path-list-new)]
    [tests : (__tl_dyn-array InlineTest) (__tl_make-array InlineTest 0)]
    [test-file-indices : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    [current-module : i64 (tltest-empty-name-id)]
    ;; Kept declarations alias their parsed slots, so origin lookups (such as
    ;; written-type spans) resolve through the runtime list as they do in check.
    [origins : parser.CompilerParseDeclOriginAliasVec
      (parser.compiler-parse-decl-origin-alias-vec-with-capacity
        (ast.ast-decl-list-len decls))]
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (let
        [slot : i64 (+ decls.offset index)]
        [path : String (ast.ast-decl-path-list-get paths index "")]
        [owner : i64
          (ast.ast-decl-path-list-owner-id paths index current-module)]
        [provenance : i64
          (ast.ast-decl-path-list-provenance-id paths index owner)]
        [keep? : bool
          (match (ast.ast-decl-list-ref-borrowed decls index)
            [(Module name)
              (set! current-module name)
              true]
            [(or (IncludeStr _ _) (IncludeStrComptime _ _) (IncludeStrLzss _ _)
                 (IncludeBin _ _))
              false]
            [(Test name body metadata span)
              (let
                [file-index : i64
                  (if combined?
                    (tltest-combined-path-file-index target-map cwd (& path))
                    (if (tltest-owned-test-path? source path)
                      0
                      -1))]
                (when
                  (and
                    (>= file-index 0)
                    (tltest-test-name-selected? (ci.intern-str name) invocation))
                  (let
                    [private-name : String
                      (tltest-private-name (array-length tests))]
                    [private-id : i64
                      (ci.intern-generated-name (& private-name))]
                    (__tl_array-push!
                      tests
                      (Case
                        (ci.intern-str name)
                        (string.copy (& path))
                        current-module
                        provenance
                        (ast.ast-source-span-start-line span)
                        body
                        private-name
                        private-id
                        (tltest-private-call-id current-module private-id)
                        (tltest-test-selection metadata invocation)
                        (ast.ast-test-metadata-timeout-ms metadata)
                        (ast.ast-test-metadata-should-fail metadata)))
                    (when
                      combined?
                      (__tl_array-push! test-file-indices file-index)))))
              false]
            [_
              (not
                (tltest-main-decl? (ast.ast-decl-list-ref-borrowed decls index)))])]
        (when
          keep?
          (parser.compiler-parse-decl-origin-alias-vec-push-key-slot!
            (&mut origins)
            (ast.ast-decl-list-len (& runtime-decls))
            1
            (parser.compiler-parse-decl-list-storage-key decls)
            slot
            (ast.ast-decl-list-ref-borrowed decls index)
            false)
          (ast.ast-decl-list-push-from
            (&mut runtime-decls)
            (& decls.slots)
            slot)
          (ast.ast-decl-path-list-push-with-owner-and-provenance-id
            (&mut runtime-paths)
            path
            owner
            provenance))))
    (parser.compiler-parse-decl-origin-alias-vec-register!
      (& runtime-decls)
      (& origins))
    (CombinedCollect runtime-decls runtime-paths tests test-file-indices)))

(define (tltest-collect-file
  [source : (& str)]
  [decls : (& ast.AstDeclList)]
  [paths : (& ast.AstDeclPathList)]
  [invocation : (& TestInvocation)])
  (:cold) : InlineCollect
  (match (tltest-collect-targets
    (compiler_load.compiler-load-normalize-path source)
    (& (tltest_name_map.with-capacity 0))
    ""
    false
    decls
    paths
    invocation)
    [(CombinedCollect runtime-decls runtime-paths tests _)
      (tltest-shuffle-tests! (&mut tests) invocation)
      (Collect runtime-decls runtime-paths tests)]))

(define (tltest-list-line [test : (& InlineTest)])
  (:cold) : String
  (match test
    [(Case name path _ _ line _ _ _ _ selection _ expected)
      (str_cat.str-cat
        (string.copy name)
        " "
        (tltest-location path line)
        " "
        (match selection
          [(Run) "[run]"]
          [(Ignored reason) (string.concat3-borrowed "[ignored: " reason "]")]
          [(SlowSkipped) "[slow-skipped]"])
        (if (string.eq expected "")
          "\n"
          (string.concat3-borrowed " [should-fail: " expected "]\n")))]))

(define (tltest-list-tests-from [tests : (& (__tl_dyn-array InlineTest))])
  (:cold) : i64
  (for [index (iterator.range 0 (array-length tests))]
    (cli_option.cli-tool-write-report
      (tltest-list-line (& (array-ref tests index))))
    unit)
  (array-length tests))

(define (tltest-list-loaded
  [source : String]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [invocation : (& TestInvocation)])
  (:cold) : i64
  (match (tltest-collect-file source (& decls) (& paths) invocation)
    [(Collect _ _ tests) (tltest-list-tests-from (& tests))]))

(define (tltest-print-expr [text : String])
  (:cold) : i64
  (ast.ast-expr-call
    (ast.ast-node-push (Var (tltest-print-error-id)))
    (ast.ast-expr-cons
      (ast.ast-node-push
        (Literal (ast.ast-lit-generated-string (string.copy (& text)))))
      (&
        (ast.ast-expr-cons
          (ast.ast-expr-cast
            (ast.ast-node-push
              (Literal (ast.ast-lit-int (string.string-length text))))
            (& (I32)))
          (& (ast.ast-expr-list-new)))))))

(define (tltest-call-expr-id [name-id : i64])
  (:cold) : i64
  (ast.ast-expr-call (ast.ast-node-push (Var name-id)) (ast.ast-expr-list-new)))

(define (tltest-runtime-call-expr-id [leaf-id : i64])
  (:cold) : i64
  (tltest-call-expr-id (tltest-runtime-call-id leaf-id)))

(define (tltest-runtime-suite-finish-expr
  [count : i64]
  [ignored : i64]
  [slow-skipped : i64])
  (:cold) : i64
  (ast.ast-expr-call
    (ast.ast-node-push
      (Var (tltest-runtime-call-id (tltest-runtime-suite-finish-id))))
    (ast.ast-expr-cons
      (ast.ast-node-push (Literal (ast.ast-lit-int count)))
      (&
        (ast.ast-expr-cons
          (ast.ast-node-push (Literal (ast.ast-lit-int ignored)))
          (&
            (ast.ast-expr-cons
              (ast.ast-node-push (Literal (ast.ast-lit-int slow-skipped)))
              (& (ast.ast-expr-list-new)))))))))

(define (tltest-location [path : (& path str)] [line : i64])
  (:cold) : String
  (if (string.eq path "")
    (str_cat.str-cat "<unknown>:" (string.int->string line))
    (str_cat.str-cat (string.copy path) ":" (string.int->string line))))

(define (tltest-running-line [test : (& InlineTest)])
  (:cold) : String
  (match test
    [(Case name path _ _ line _ _ _ _ _ _ _)
      (str_cat.str-cat
        "test "
        (string.copy name)
        " "
        (tltest-location path line)
        "\n")]))

(define (tltest-ok-line [test : (& InlineTest)])
  (:cold) : String
  (match test
    [(Case name _ _ _ _ _ _ _ _ _ _ _)
      (str_cat.str-cat "ok " (string.copy name) "\n")]))

(define (tltest-failed-line [test : (& InlineTest)])
  (:cold) : String
  (match test
    [(Case name path _ _ line _ _ _ _ _ _ _)
      (str_cat.str-cat
        "FAILED "
        (string.copy name)
        " "
        (tltest-location path line)
        "\n")]))

(define (tltest-print-runtime-write-params)
  (:cold) : ast.AstParamList
  (ast.ast-param-cons
    (& (ast.ast-param-id (tltest-fd-id) (I32) false))
    (&
      (ast.ast-param-cons
        (& (ast.ast-param-id (tltest-buf-id) (ast.ast-ty-ptr (& (U8))) false))
        (&
          (ast.ast-param-cons
            (& (ast.ast-param-id (tltest-n-id) (I32) false))
            (& (ast.ast-param-list-new))))))))

(define (tltest-linux-write-ptr-arg)
  (:cold) : i64
  (ast.ast-node-push
    (Unsafe
      (ast.ast-expr-cons
        (ast.ast-expr-cast
          (ast.ast-expr-ptr-to-int (ast.ast-node-push (Var (tltest-buf-id))))
          (& (I64)))
        (& (ast.ast-expr-list-new))))))

(define (tltest-linux-write-syscall)
  (:cold) : i64
  (ast.ast-node-push
    (Unsafe
      (ast.ast-expr-cons
        (ast.ast-expr-syscall
          (ast.ast-expr-cons
            (ast.ast-node-push (Literal (ast.ast-lit-int 1)))
            (&
              (ast.ast-expr-cons
                (ast.ast-expr-cast
                  (ast.ast-node-push (Var (tltest-fd-id)))
                  (& (I64)))
                (&
                  (ast.ast-expr-cons
                    (tltest-linux-write-ptr-arg)
                    (&
                      (ast.ast-expr-cons
                        (ast.ast-expr-cast
                          (ast.ast-node-push (Var (tltest-n-id)))
                          (& (I64)))
                        (& (ast.ast-expr-list-new))))))))))
        (& (ast.ast-expr-list-new))))))

(define (tltest-linux-print-runtime-write-decl)
  (:cold) : ast.AstDecl
  (ast.ast-decl-def-fn-id
    (tltest-write-id)
    (tltest-print-runtime-write-params)
    (I32)
    (ast.ast-expr-cast (tltest-linux-write-syscall) (& (I32)))))

(define (tltest-windows-get-std-handle-decl)
  (:cold) : ast.AstDecl
  (ast.ast-decl-extern-id
    (tltest-get-std-handle-id)
    (Function)
    (Metadata
      (C)
      (ci.intern-id-from-renderable (ci.intern-generated-name "GetStdHandle"))
      (ast.ast-extern-link-input-list-new)
      (ast.ast-extern-metadata-flags true false)
      No)
    (ast.ast-ty-func
      (ast.ast-type-cons (& (I32)) (& (ast.ast-type-list-new)))
      (& (I64)))))

(define (tltest-windows-write-file-decl)
  (:cold) : ast.AstDecl
  (ast.ast-decl-extern-id
    (tltest-write-file-id)
    (Function)
    (Metadata
      (C)
      (ci.intern-id-from-renderable (ci.intern-generated-name "WriteFile"))
      (ast.ast-extern-link-input-list-new)
      (ast.ast-extern-metadata-flags true false)
      No)
    (ast.ast-ty-func
      (ast.ast-type-cons
        (& (I64))
        (&
          (ast.ast-type-cons
            (& (ast.ast-ty-ptr (& (U8))))
            (&
              (ast.ast-type-cons
                (& (I32))
                (&
                  (ast.ast-type-cons
                    (& (ast.ast-ty-mut-ptr (& (I32))))
                    (&
                      (ast.ast-type-cons (& (I64)) (& (ast.ast-type-list-new)))))))))))
      (& (I32)))))

(define (tltest-windows-get-stderr-handle-expr)
  (:cold) : i64
  (ast.ast-expr-call
    (ast.ast-node-push (Var (tltest-get-std-handle-id)))
    (ast.ast-expr-cons
      (ast.ast-expr-cast
        (ast.ast-node-push (Literal (ast.ast-lit-int -12)))
        (& (I32)))
      (& (ast.ast-expr-list-new)))))

(define (tltest-windows-write-file-call)
  (:cold) : i64
  (ast.ast-expr-call
    (ast.ast-node-push (Var (tltest-write-file-id)))
    (ast.ast-expr-cons
      (ast.ast-node-push (Var (tltest-handle-id)))
      (&
        (ast.ast-expr-cons
          (ast.ast-node-push (Var (tltest-buf-id)))
          (&
            (ast.ast-expr-cons
              (ast.ast-node-push (Var (tltest-n-id)))
              (&
                (ast.ast-expr-cons
                  (ast.ast-node-push
                    (PtrNull
                      (ast.ty-node-push (& (ast.ast-ty-mut-ptr (& (I32)))))))
                  (&
                    (ast.ast-expr-cons
                      (ast.ast-node-push (Literal (ast.ast-lit-int 0)))
                      (& (ast.ast-expr-list-new)))))))))))))

(define (tltest-windows-write-body)
  (:cold) : i64
  (ast.ast-expr-let
    (ast.ast-let-binding-cons
      (&
        (ast.ast-let-binding-id
          (tltest-handle-id)
          (Some (I64))
          (tltest-windows-get-stderr-handle-expr)))
      (&
        (ast.ast-let-binding-cons
          (&
            (ast.ast-let-binding-id
              (tltest-ok-id)
              (Some (I32))
              (tltest-windows-write-file-call)))
          (& (ast.ast-let-binding-list-new)))))
    (ast.ast-expr-if
      (ast.ast-expr-binary
        (Eq)
        (ast.ast-node-push (Var (tltest-ok-id)))
        (ast.ast-expr-cast
          (ast.ast-node-push (Literal (ast.ast-lit-int 0)))
          (& (I32))))
      (ast.ast-expr-cast
        (ast.ast-node-push (Literal (ast.ast-lit-int -1)))
        (& (I32)))
      (ast.ast-node-push (Var (tltest-n-id))))))

(define (tltest-windows-print-runtime-write-decl)
  (:cold) : ast.AstDecl
  (ast.ast-decl-def-fn-id
    (tltest-write-id)
    (tltest-print-runtime-write-params)
    (I32)
    (tltest-windows-write-body)))

(define (tltest-print-runtime-write-decl
  [target : be_state.CompilerBackendTarget])
  (:cold) : ast.AstDecl
  (match target
    [(Linux) (tltest-linux-print-runtime-write-decl)]
    [(Windows) (tltest-windows-print-runtime-write-decl)]))

(define (tltest-print-param-list)
  (:cold) : ast.AstParamList
  (ast.ast-param-cons
    (& (ast.ast-param-id (tltest-text-id) (String) false))
    (&
      (ast.ast-param-cons
        (& (ast.ast-param-id (tltest-n-id) (I32) false))
        (& (ast.ast-param-list-new))))))

(define (tltest-print-runtime-write-call)
  (:cold) : i64
  (ast.ast-expr-call
    (ast.ast-node-push (Var (tltest-write-id)))
    (ast.ast-expr-cons
      (ast.ast-expr-cast
        (ast.ast-node-push (Literal (ast.ast-lit-int 2)))
        (& (I32)))
      (&
        (ast.ast-expr-cons
          (ast.ast-node-push
            (Unsafe
              (ast.ast-expr-cons
                (ast.ast-expr-string-data
                  (ast.ast-node-push (Var (tltest-text-id))))
                (& (ast.ast-expr-list-new)))))
          (&
            (ast.ast-expr-cons
              (ast.ast-node-push (Var (tltest-n-id)))
              (& (ast.ast-expr-list-new)))))))))

(define (tltest-print-runtime-print-decl)
  (:cold) : ast.AstDecl
  (ast.ast-decl-def-fn-id
    (tltest-print-error-id)
    (tltest-print-param-list)
    (Unit)
    (ast.ast-node-push
      (Begin
        (ast.ast-expr-cons
          (tltest-print-runtime-write-call)
          (&
            (ast.ast-expr-cons
              (ast.ast-node-push (Literal (Unit)))
              (& (ast.ast-expr-list-new)))))))))

;; Growing a declaration list in place can move its storage. Alias its first
;; COUNT slots back to the storage KEY and OFFSET they had before the growth,
;; so origin lookups (such as written-type spans) still reach the parser.
(define (tltest-decl-list-origins-follow!
  [decls : (& decls ast.AstDeclList)]
  [key : i64]
  [offset : i64]
  [count : i64])
  (:cold) : unit
  (unless
    (= (parser.compiler-parse-decl-list-storage-key decls) key)
    (parser.compiler-parse-decl-origin-register-alias-record!
      decls
      0
      count
      key
      offset
      false)))

;; The harness typechecks inside lowering on the serial job. Give that job the
;; parser capability its cfgs name, as typecheck requests do, so diagnostics
;; read the origins the parser recorded (#10699).
(define (tltest-lower-harness
  [lower-state : lower.CompilerLowerState]
  [entry-path : String]
  [program : ast.AstProgram]
  [paths : ast.AstDeclPathList]
  [mode : lower.CompilerLowerMode]
  [roots : cli_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [cache-scope : String])
  (:cold) : lower.ResultCompilerLower
  (tc_core.tc-job-state-set-parser-control!
    (tc_core.tc-serial-job-state)
    (parser.compiler-parse-control-from-cfg cfgs))
  (lower.lower-compiler-program-with-decl-paths-mode-cache-and-state
    lower-state
    entry-path
    program
    paths
    mode
    roots
    cfgs
    cache-scope))

(define (tltest-program-with-print-runtime
  [program : (& ast.AstProgram)]
  [target : be_state.CompilerBackendTarget])
  (:cold) : ast.AstProgram
  (match program
    [(Program decls)
      (let
        [windows? : bool (be_facts.compiler-backend-target-windows? target)]
        [out : ast.AstDeclList
          (ast.ast-decl-list-with-capacity
            (+
              (ast.ast-decl-list-len decls)
              (if windows?
                4
                2)))]
        (when
          windows?
          (ast.ast-decl-list-push
            (&mut out)
            (tltest-windows-get-std-handle-decl))
          (ast.ast-decl-list-push (&mut out) (tltest-windows-write-file-decl)))
        (ast.ast-decl-list-push
          (&mut out)
          (tltest-print-runtime-write-decl target))
        (ast.ast-decl-list-push (&mut out) (tltest-print-runtime-print-decl))
        (let
          [runtime-count : i64 (ast.ast-decl-list-len (& out))]
          (ast.ast-decl-list-append-from (&mut out) decls 0)
          (parser.compiler-parse-decl-origin-register-list-aliases!
            (& out)
            runtime-count
            decls))
        (ast.ast-program out))]))

;; Generated runtime, main and combined harness declarations are not physically
;; present in any source file, so their provenance lane names the synthetic
;; harness source instead of borrowing a module id or a display path id.
(define (tltest-generated-harness-provenance-id)
  (:cold) : i64
  (ci.intern-generated-canonical-name "<generated test harness>"))

(define (tltest-paths-with-print-runtime-count
  [count : i64]
  [runtime-path-id : i64]
  [paths : ast.AstDeclPathList])
  (:cold) : ast.AstDeclPathList
  (if (<= count 0)
    paths
    (ast.ast-decl-path-list-prepend-builder-with-owner-and-provenance-id
      "<generated test runtime>"
      runtime-path-id
      (tltest-generated-harness-provenance-id)
      (tltest-paths-with-print-runtime-count (- count 1) runtime-path-id paths))))

(define (tltest-paths-with-print-runtime
  [target : be_state.CompilerBackendTarget]
  [paths : ast.AstDeclPathList])
  (:cold) : ast.AstDeclPathList
  (let
    [runtime-path-id : i64
      (ci.intern-generated-canonical-name "<generated test runtime>")]
    (match target
      [(Linux) (tltest-paths-with-print-runtime-count 2 runtime-path-id paths)]
      [(Windows)
        (tltest-paths-with-print-runtime-count 4 runtime-path-id paths)])))

(define (tltest-protocol-module-id)
  (:cold) : i64
  (ci.intern-generated-canonical-name "__tl_test_protocol"))

(define (tltest-protocol-call-id [name : (& str)])
  (:cold) : i64
  (let
    [owner : i64 (tltest-protocol-module-id)]
    [leaf : i64 (ci.intern (string.copy name))]
    (ci.intern-generated-canonical-qualified-name
      (tc_core.tc-hygiene-global-context-name
        (ci.intern-str owner)
        (ci.intern-str leaf))
      owner
      leaf)))

(define (tltest-add-protocol
  [program : ast.AstProgram]
  [paths : ast.AstDeclPathList]
  [cfgs : sym_i64_env.SymI64Env])
  (:cold) : InlineRuntimeDecls
  (match (parser.parse-ast-source-with-cfg
    (&
      (str_cat.str-cat
        (string.copy (& tltest-protocol-source))
        (string.copy (& tltest-child-source))))
    (cfg_core.compiler-cfg-enable cfgs "test-harness-fragment"))
    [(Err message)
      (io.panic
        (str_cat.str-cat "test: invalid embedded harness protocol: " message))]
    [(Ok parsed)
      (match parsed
        [(Program protocol)
          (match program
            [(Program program-decls)
              (let
                [decls : ast.AstDeclList (deref program-decls)]
                [out-paths : ast.AstDeclPathList paths]
                [module-id : i64 (tltest-protocol-module-id)]
                [program-key : i64
                  (parser.compiler-parse-decl-list-storage-key (& decls))]
                [program-offset : i64 decls.offset]
                [program-count : i64 (ast.ast-decl-list-len (& decls))]
                (ast.ast-decl-list-push
                  (&mut decls)
                  (ast.ast-decl-module-id module-id))
                (ast.ast-decl-list-append-from
                  (&mut decls)
                  (& (deref protocol))
                  0)
                (for [_i
                  (iterator.range
                    0
                    (+ 1 (ast.ast-decl-list-len (& (deref protocol)))))]
                  (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                    (&mut out-paths)
                    "<generated test protocol>"
                    module-id
                    (tltest-generated-harness-provenance-id)))
                (tltest-decl-list-origins-follow!
                  (& decls)
                  program-key
                  program-offset
                  program-count)
                (Decls decls out-paths))])])]))

(define (tltest-int-expr [value : i64])
  (:cold) : i64
  (ast.ast-node-push (Literal (ast.ast-lit-int value))))

(define (tltest-call-unary [name : i64] [arg : i64])
  (:cold) : i64
  (ast.ast-expr-call
    (ast.ast-node-push (Var name))
    (ast.ast-expr-cons arg (& (ast.ast-expr-list-new)))))

(define (tltest-select-local [name : i64] [expr : i64] [body : i64])
  (:cold) : i64
  (ast.ast-expr-let
    (ast.ast-let-binding-cons
      (& (ast.ast-let-binding-id name (Some (I64)) expr))
      (& (ast.ast-let-binding-list-new)))
    body))

;; The selected child writes a status only after the case and assertion
;; boundary both return. Running names and summaries are coordinator output.
(define (tltest-selected-case-expr [call-id : i64])
  (:cold) : i64
  (let
    [begin-output : i64
      (ast.ast-expr-call
        (ast.ast-node-push
          (Var (tltest-runtime-call-id (tltest-runtime-suite-output-id))))
        (ast.ast-expr-cons
          (tltest-call-expr-id (tltest-protocol-call-id "case-message-address"))
          (&
            (ast.ast-expr-cons
              (tltest-call-expr-id
                (tltest-protocol-call-id "case-message-capacity"))
              (& (ast.ast-expr-list-new))))))]
    [retain-output : i64
      (ast.ast-expr-call
        (ast.ast-node-push
          (Var (tltest-protocol-call-id "retain-case-message!")))
        (ast.ast-expr-cons
          (tltest-runtime-call-expr-id
            (ci.intern "runtime-test-output-byte-count"))
          (&
            (ast.ast-expr-cons
              (tltest-runtime-call-expr-id
                (ci.intern "runtime-test-output-exceeded?"))
              (& (ast.ast-expr-list-new))))))]
    [case-status : i64
      (ast.ast-expr-if
        (tltest-runtime-call-expr-id (tltest-runtime-case-finish-id))
        (tltest-int-expr 1)
        (tltest-int-expr 0))]
    [body : ast.AstExprList (ast.ast-expr-list-new)]
    (ast.ast-expr-list-push
      (&mut body)
      (ast.ast-node-push
        (Unsafe (ast.ast-expr-cons begin-output (& (ast.ast-expr-list-new))))))
    (ast.ast-expr-list-push (&mut body) (tltest-call-expr-id call-id))
    (ast.ast-expr-list-push
      (&mut body)
      (tltest-runtime-call-expr-id (ci.intern "runtime-test-seal-output!")))
    (ast.ast-expr-list-push (&mut body) retain-output)
    (ast.ast-expr-list-push (&mut body) case-status)
    (ast.ast-node-push (Begin body))))

(define (tltest-selected-case-tree
  [tests : (& (__tl_dyn-array InlineTest))]
  [ordinal : i64]
  [lo : i64]
  [hi : i64])
  (:cold) : i64
  (cond
    [(>= lo hi) (tltest-int-expr 2)]
    [(= (+ lo 1) hi)
      (match (& (array-ref tests lo))
        [(Case _ _ _ _ _ _ _ _ call selection _ _)
          (match selection
            [(Run)
              (ast.ast-expr-if
                (ast.ast-expr-binary (Eq) ordinal (tltest-int-expr lo))
                (tltest-selected-case-expr call)
                (tltest-int-expr 2))]
            [_ (tltest-int-expr 2)])])]
    [else
      (let
        [mid : i64 (+ lo (/ (- hi lo) 2))]
        (ast.ast-expr-if
          (ast.ast-expr-binary (Lt) ordinal (tltest-int-expr mid))
          (tltest-selected-case-tree tests ordinal lo mid)
          (tltest-selected-case-tree tests ordinal mid hi)))]))

(define (tltest-legacy-exprs-from
  [tests : (& (__tl_dyn-array InlineTest))]
  [ordinal : i64]
  [out : ast.AstExprList])
  (:cold) : ast.AstExprList
  (if (< ordinal 0)
    out
    (match (& (array-ref tests ordinal))
      [(Case _ _ _ _ _ _ _ _ call selection _ expected)
        (match selection
          [(Run)
            (let
              [index : i64 (tltest-int-expr ordinal)]
              [start : i64
                (tltest-call-unary
                  (tltest-protocol-call-id "begin-legacy-case!")
                  index)]
              [finish : i64
                (ast.ast-expr-call
                  (ast.ast-node-push
                    (Var (tltest-protocol-call-id "finish-legacy-case!")))
                  (ast.ast-expr-cons
                    index
                    (&
                      (ast.ast-expr-cons
                        (tltest-selected-case-expr call)
                        (&
                          (ast.ast-expr-cons
                            (ast.ast-node-push
                              (Literal (Bool (not (string.eq expected "")))))
                            (& (ast.ast-expr-list-new))))))))]
              [body : i64
                (ast.ast-node-push
                  (Begin
                    (ast.ast-expr-cons
                      start
                      (& (ast.ast-expr-cons finish (& (ast.ast-expr-list-new)))))))]
              (tltest-legacy-exprs-from
                tests
                (- ordinal 1)
                (ast.ast-expr-cons
                  (ast.ast-expr-if
                    (tltest-call-expr-id
                      (tltest-protocol-call-id "legacy-halted?"))
                    (ast.ast-node-push (Literal (Unit)))
                    body)
                  (& out))))]
          [_ (tltest-legacy-exprs-from tests (- ordinal 1) out)])])))

(define (tltest-legacy-exprs [tests : (& (__tl_dyn-array InlineTest))])
  (:cold) : i64
  (ast.ast-node-push
    (Begin
      (tltest-legacy-exprs-from
        tests
        (- (array-length tests) 1)
        (ast.ast-expr-cons
          (tltest-call-expr-id (tltest-protocol-call-id "legacy-status"))
          (& (ast.ast-expr-list-new)))))))

(define (tltest-file-runner-expr [tests : (& (__tl_dyn-array InlineTest))])
  (:cold) : i64
  (let
    [name : i64 (ci.intern-generated-name "__tl_inline_ordinal")]
    [ordinal : i64 (ast.ast-node-push (Var name))]
    (tltest-select-local
      name
      (tltest-call-expr-id (tltest-protocol-call-id "selected-ordinal"))
      (ast.ast-expr-if
        (ast.ast-expr-binary (Eq) ordinal (tltest-int-expr -1))
        (tltest-legacy-exprs tests)
        (tltest-selected-case-tree tests ordinal 0 (array-length tests))))))

(define (tltest-executable-main [body : i64])
  (:cold) : ast.AstDecl
  (ast.ast-decl-def-fn-id
    (tltest-main-id)
    (ast.ast-param-list-new)
    (I64)
    (tltest-call-unary (tltest-protocol-call-id "commit-status!") body)))

(define (tltest-main-exprs-from
  [tests : (& (__tl_dyn-array InlineTest))]
  [index : i64]
  [out : ast.AstExprList])
  (:cold) : ast.AstExprList
  (if (< index 0)
    out
    (match (& (array-ref tests index))
      [(Case _ _ _ _ _ _ _ _ call-id selection _ _)
        (match selection
          [(Run)
            (tltest-main-exprs-from
              tests
              (- index 1)
              (ast.ast-expr-cons
                (tltest-runtime-call-expr-id (tltest-runtime-case-begin-id))
                (&
                  (ast.ast-expr-cons
                    (tltest-print-expr
                      (tltest-running-line (& (array-ref tests index))))
                    (&
                      (ast.ast-expr-cons
                        (tltest-call-expr-id call-id)
                        (&
                          (ast.ast-expr-cons
                            (ast.ast-expr-if
                              (tltest-runtime-call-expr-id
                                (tltest-runtime-case-finish-id))
                              (tltest-print-expr
                                (tltest-failed-line (& (array-ref tests index))))
                              (tltest-print-expr
                                (tltest-ok-line (& (array-ref tests index)))))
                            (& out)))))))))]
          [_ (tltest-main-exprs-from tests (- index 1) out)])])))

(define (tltest-selection-counts
  [tests : (& tests (__tl_dyn-array InlineTest))]
  [wanted : i64])
  (:cold) : i64
  (let
    [count : i64 0]
    (for [index (iterator.range 0 (array-length tests))]
      (match (& (array-ref tests index))
        [(Case _ _ _ _ _ _ _ _ _ selection _ _)
          (let
            [kind : i64
              (match selection
                [(Run) 0]
                [(Ignored _) 1]
                [(SlowSkipped) 2])]
            (if (= kind wanted)
              (+= count 1)
              unit))]))
    count))

(define (tltest-main-exprs [tests : (& (__tl_dyn-array InlineTest))])
  (:cold) : ast.AstExprList
  (let
    [count : i64 (array-length tests)]
    [ignored : i64 (tltest-selection-counts tests 1)]
    [slow-skipped : i64 (tltest-selection-counts tests 2)]
    (ast.ast-expr-cons
      (tltest-runtime-call-expr-id (tltest-runtime-suite-begin-id))
      (&
        (tltest-main-exprs-from
          tests
          (- count 1)
          (ast.ast-expr-cons
            (tltest-runtime-suite-finish-expr count ignored slow-skipped)
            (& (ast.ast-expr-list-new))))))))

(define (tltest-test-decls-onto
  [tests : (& tests (__tl_dyn-array InlineTest))]
  [index : i64]
  [out : ast.AstDeclList])
  (:cold) : ast.AstDeclList
  (if (< index 0)
    out
    (match (& (array-ref tests index))
      [(Case _ _ module-id _ _ body _ private-id _ _ _ _)
        (tltest-test-decls-onto
          tests
          (- index 1)
          (ast.ast-decl-list-prepend-builder
            (ast.ast-decl-module-id module-id)
            (ast.ast-decl-list-prepend-builder
              (ast.ast-decl-def-fn-id
                private-id
                (ast.ast-param-list-new)
                (Unit)
                body)
              out)))])))

(define (tltest-runtime-import)
  (:cold) : ast.AstDecl
  (Import
    (ast.ast-decl-meta-runtime-with-aggregate-markers 0)
    (Spec
      (Module)
      "stdlib.runtime"
      (Some cbi.compiler-builtin-id-runtime-module)
      (Some (tltest-runtime-import-alias-id))
      (box (ast.ast-decl-span-fallback)))))

(define (tltest-main-decls
  [tests : (& tests (__tl_dyn-array InlineTest))]
  [executable? : bool])
  (:cold) : ast.AstDeclList
  (ast.ast-decl-cons
    (& (ast.ast-decl-module-id (tltest-empty-name-id)))
    (&
      (ast.ast-decl-cons
        (& (tltest-runtime-import))
        (&
          (ast.ast-decl-cons
            (&
              (if executable?
                (tltest-executable-main
                  (ast.ast-expr-if
                    (ast.ast-expr-binary
                      (Eq)
                      (tltest-call-expr-id
                        (tltest-protocol-call-id "selected-file"))
                      (tltest-int-expr 0))
                    (tltest-file-runner-expr tests)
                    (tltest-int-expr 2)))
                (tltest-main-decl tests)))
            (& (ast.ast-decl-list-new))))))))

(define (tltest-main-paths [source : (& str)])
  (:cold) : ast.AstDeclPathList
  (let
    [paths : ast.AstDeclPathList (ast.ast-decl-path-list-with-capacity 3)]
    (for [_index (iterator.range 0 3)]
      (ast.ast-decl-path-list-push-with-owner-and-provenance-id
        (&mut paths)
        (string.copy source)
        cbi.compiler-builtin-id-fix-empty
        (tltest-generated-harness-provenance-id)))
    paths))

(define (tltest-generated-test-decls
  [tests : (& (__tl_dyn-array InlineTest))]
  [executable? : bool])
  (:cold) : ast.AstDeclList
  (tltest-test-decls-onto
    tests
    (- (array-length tests) 1)
    (tltest-main-decls tests executable?)))

(define (tltest-generated-typecheck-decls
  [tests : (& tests (__tl_dyn-array InlineTest))])
  (:cold) : ast.AstDeclList
  (tltest-test-decls-onto
    tests
    (- (array-length tests) 1)
    (ast.ast-decl-list-new)))

(define (tltest-generated-test-paths
  [source : String]
  [tests : (& (__tl_dyn-array InlineTest))])
  (:cold) : ast.AstDeclPathList
  (tltest-test-paths-onto
    tests
    (- (array-length tests) 1)
    (tltest-main-paths (& source))))

(define (tltest-generated-typecheck-paths
  [tests : (& tests (__tl_dyn-array InlineTest))])
  (:cold) : ast.AstDeclPathList
  (tltest-test-paths-onto
    tests
    (- (array-length tests) 1)
    (ast.ast-decl-path-list-new)))

(define (tltest-test-paths-onto
  [tests : (& tests (__tl_dyn-array InlineTest))]
  [index : i64]
  [out : ast.AstDeclPathList])
  (:cold) : ast.AstDeclPathList
  (if (< index 0)
    out
    (match (& (array-ref tests index))
      [(Case _ path module-id provenance-id _ _ _ _ _ _ _ _)
        (tltest-test-paths-onto
          tests
          (- index 1)
          (ast.ast-decl-path-list-prepend-builder-with-owner-and-provenance-id
            (string.copy path)
            module-id
            provenance-id
            (ast.ast-decl-path-list-prepend-builder-with-owner-and-provenance-id
              (string.copy path)
              module-id
              provenance-id
              out)))])))

(define (tltest-main-decl [tests : (& tests (__tl_dyn-array InlineTest))])
  (:cold) : ast.AstDecl
  (ast.ast-decl-def-fn-id
    (tltest-main-id)
    (ast.ast-param-list-new)
    (I64)
    (ast.ast-node-push (Begin (tltest-main-exprs tests)))))

(define (tltest-reach-mark-name-id
  [names : tltest_name_map.Map]
  [name-id : i64])
  (:cold) : tltest_name_map.Map
  (let
    [result : tltest_name_map.Map names]
    [_inserted : bool
      (tltest_name_map.insert-if-absent-ref!
        (&mut result)
        (csym.compiler-symbol-name-id-key name-id)
        1)]
    result))

;; Source calls may carry module qualification or an import-alias dot path.
;; Runtime declarations use the bare source ID, so retain that parsed leaf ID
;; alongside the full structural identity without reconstructing any spelling.
(define (tltest-reach-name-source-base-id
  [session : cis.InternStructuralSessionHandle]
  [name-id : i64])
  (:cold) : i64
  (let
    ;; The initial syntax unwrap must use this owner too: a compatibility
    ;; classifier can mistake a colliding installed-pool ID for a macro global.
    [source-id : i64
      (if (cis.intern-structural-session-source-name-component-valid?
        session
        name-id)
        name-id
        (cis.intern-structural-session-syntax-source-name-id-or
          session
          name-id
          name-id))]
    [source-names : ci.InternSourceNameSessionHandle
      (cis.intern-structural-session-handle-source-names session)]
    (if (cis.intern-structural-session-source-name-component-valid?
      session
      source-id)
      (if (ci.intern-source-name-session-handle-qualified?
        source-names
        source-id)
        (ci.intern-source-name-session-handle-qualified-base-id
          source-names
          source-id)
        source-id)
      (match (cis.intern-structural-session-record-for-raw session source-id)
        [(Some record)
          (cond
            [(= record.kind (ci.intern-structural-kind-pair)) record.right-id]
            [(= record.kind (ci.intern-structural-kind-triple))
              (cis.intern-structural-key-raw
                (cis.intern-structural-session-composite-pair-key
                  session
                  record.middle-id
                  record.right-id))]
            [else source-id])]
        [(No) source-id]))))

(define (tltest-reach-name-dot-leaf-id
  [session : cis.InternStructuralSessionHandle]
  [name-id : i64])
  (:cold) : i64
  (let
    [base-id : i64 (tltest-reach-name-source-base-id session name-id)]
    [source-names : ci.InternSourceNameSessionHandle
      (cis.intern-structural-session-handle-source-names session)]
    (if (and
      (cis.intern-structural-session-source-name-component-valid?
        session
        base-id)
      (ci.intern-source-name-session-handle-dotted? source-names base-id))
      (ci.intern-source-name-session-handle-dotted-final-id
        source-names
        base-id)
      base-id)))

;; Before typechecking, a dotted name can project from global storage rather
;; than name an imported member. Retain its first source component as a possible
;; owner; keeping only the final leaf drops the global and its initializer.
(define (tltest-reach-mark-dotted-root
  [session : cis.InternStructuralSessionHandle]
  [names : tltest_name_map.Map]
  [name-id : i64])
  (:cold) : tltest_name_map.Map
  (let
    [source-names : ci.InternSourceNameSessionHandle
      (cis.intern-structural-session-handle-source-names session)]
    (if (and
      (cis.intern-structural-session-source-name-component-valid?
        session
        name-id)
      (ci.intern-source-name-session-handle-dotted? source-names name-id))
      (tltest-reach-mark-name-id
        names
        (ci.intern-source-name-session-handle-leading-dot-id
          source-names
          name-id))
      names)))

(define (tltest-reach-mark-source-name
  [session : cis.InternStructuralSessionHandle]
  [names : tltest_name_map.Map]
  [name-id : i64])
  (:cold) : tltest_name_map.Map
  (let
    [marked : tltest_name_map.Map (tltest-reach-mark-name-id names name-id)]
    [base-id : i64 (tltest-reach-name-source-base-id session name-id)]
    [with-slash-base : tltest_name_map.Map
      (if (not (= base-id name-id))
        (tltest-reach-mark-name-id marked base-id)
        marked)]
    [with-root : tltest_name_map.Map
      (tltest-reach-mark-dotted-root
        session
        with-slash-base
        (tltest-reach-name-source-base-id session name-id))]
    [leaf-id : i64 (tltest-reach-name-dot-leaf-id session name-id)]
    (if (= leaf-id base-id)
      with-root
      (tltest-reach-mark-name-id with-root leaf-id))))

(define (tltest-reachable-name-marked?
  [session : cis.InternStructuralSessionHandle]
  [names : (& names tltest_name_map.Map)]
  [name-id : i64])
  (:cold) : bool
  (let
    [key-id : i64 (csym.compiler-symbol-name-id-key name-id)]
    [base-id : i64 (tltest-reach-name-source-base-id session name-id)]
    [leaf-id : i64 (tltest-reach-name-dot-leaf-id session name-id)]
    (or
      (tltest_name_map.contains? names key-id)
      (and
        (not (= base-id name-id))
        (tltest_name_map.contains?
          names
          (csym.compiler-symbol-name-id-key base-id)))
      (and
        (not (= leaf-id base-id))
        (tltest_name_map.contains?
          names
          (csym.compiler-symbol-name-id-key leaf-id))))))

(define (tltest-generated-comptime-decl? [decl : (& ast.AstDecl)])
  (:cold) : bool
  (match (ast.ast-decl-generated-meta decl)
    [(Some _ _ _ _) true]
    [(No) false]))

(define (tltest-reach-mark-string-snapshot-runtime
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  ;; Harness pruning runs before lowering emits raw `tl_substring` helper calls,
  ;; so keep the TypeLisp runtime body whenever a reachable test path may
  ;; synthesize a String snapshot or source substring call.
  (tltest-reach-mark-name-id names cbi.compiler-builtin-id-runtime-substring))

;; Generated-module imports and declaration macro calls resolve owner-written
;; `eq-<name>`/`hash-<name>` hooks by reflection after pruning. Mark a sentinel
;; so those hooks and their callees survive pruning.
(define (tltest-reach-mark-owner-eq-hash-hooks [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (tltest-reach-mark-name-id names (ci.intern "__tl-owner-eq-hash")))

;: Return whether NAME-ID spells an owner equality or hash hook.
(define (tltest-owner-eq-hash-hook-name? [name-id : i64])
  (:cold) : bool
  (let
    [name : String (ci.intern-str name-id)]
    (or
      (string.is-string-prefix-at (& name) "eq-" 0)
      (string.is-string-prefix-at (& name) "hash-" 0))))

;; Harness pruning runs before macro expansion expands `with-scratch`,
;; `with-escape`, or `clone.deep` into calls to owner-written `clone-<name>`
;; hooks. Mark a sentinel so those hooks and their callees survive pruning.
(define (tltest-reach-mark-clone-out-hooks [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (tltest-reach-mark-name-id names (ci.intern "__tl-clone-out")))

(define (tltest-reach-mark-atomic-runtime-for-call
  [session : cis.InternStructuralSessionHandle]
  [name-id : i64]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  ;; Inline harness pruning precedes lowering. Preserve exactly the TypeLisp
  ;; runtime export that a reachable public/wrapper atomic call can target.
  (let
    [helper-id : i64
      (lower.lower-runtime-prelude-string-helper-id session name-id)]
    (if (< helper-id 0)
      names
      (tltest-reach-mark-name-id names helper-id))))

(define (tltest-reach-mark-lowered-runtime-for-call
  [session : cis.InternStructuralSessionHandle]
  [name-id : i64]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (let
    [base-id : i64 (tc_core.tc-qualified-name-base-id name-id)]
    [runtime-names : tltest_name_map.Map
      (tltest-reach-mark-atomic-runtime-for-call session name-id names)]
    [clone-names : tltest_name_map.Map
      (if (string.eq
        (ci.intern-str (tltest-reach-name-dot-leaf-id session name-id))
        "deep")
        (tltest-reach-mark-clone-out-hooks runtime-names)
        runtime-names)]
    (cond
      [(or
          (= base-id cbi.compiler-builtin-id-runtime-substring)
          (= base-id (cbi.compiler-builtin-ctfe-ref 93)))
        (tltest-reach-mark-string-snapshot-runtime clone-names)]
      [else clone-names])))

(define (tltest-reach-mark-expr-list
  [session : cis.InternStructuralSessionHandle]
  [exprs : ast.AstExprList]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (for [index (iterator.range 0 (ast.ast-expr-list-len (& exprs)))]
    (set!
      names
      (tltest-reach-mark-expr
        session
        (ast.ast-expr-list-get (& exprs) index 0)
        names)))
  names)

(define (tltest-reach-mark-children
  [session : cis.InternStructuralSessionHandle]
  [node-id : i64]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (tltest-reach-mark-expr-list
    session
    (ast.ast-expr-child-ids (ast.ast-node-get node-id))
    names))

;; A String literal names a declaration like a source name: mark it with its
;; first and last dot components, the possible owner and the bare leaf runtime
;; declarations use (`"lib.helper"`, `"alias.helper"`).
(define (tltest-reach-mark-literal-name
  [session : cis.InternStructuralSessionHandle]
  [names : tltest_name_map.Map]
  [string-id : i64])
  (:cold) : tltest_name_map.Map
  (let
    [text : String (ci.intern-str string-id)]
    [dot : u8 (cast '.' : u8)]
    [first-dot : i64 (string.index-of-byte (& text) 0 dot)]
    [last-dot : i64 first-dot]
    [next-dot : i64 first-dot]
    [marked : tltest_name_map.Map
      (tltest-reach-mark-source-name session names string-id)]
    (if (< first-dot 0)
      marked
      (begin
        (while (>= next-dot 0)
          (set! last-dot next-dot)
          (set! next-dot (string.index-of-byte (& text) (+ last-dot 1) dot)))
        (tltest-reach-mark-name-id
          (tltest-reach-mark-name-id
            marked
            (ci.intern (string.substring (& text) 0 first-dot)))
          (ci.intern
            (string.substring
              (& text)
              (+ last-dot 1)
              (- (string.string-length (& text)) (+ last-dot 1)))))))))

;; Macro expansion runs after harness pruning, so a declaration a macro names
;; through `(comptime.expr-var "name")` or `expr-set-var` is marked here like a
;; reference. A computed name is not known before expansion (#11196).
(define (tltest-reach-mark-expr-var-literal
  [session : cis.InternStructuralSessionHandle]
  [func : i64]
  [args : (& args ast.AstExprList)]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (if (> (ast.ast-expr-list-len args) 0)
    (match (ast.ast-expr-unspan
      (& (ast.ast-node-get (ast.ast-expr-list-get args 0 -1))))
      [(Literal (String string-id))
        (match (ast.ast-expr-unspan (& (ast.ast-node-get func)))
          [(Var name)
            (let
              [leaf : i64 (tltest-reach-name-dot-leaf-id session name)]
              (tltest-synthetic-ids-refresh!)
              (if (or
                (= leaf tltest-expr-var-id-cache)
                (= leaf tltest-expr-set-var-id-cache))
                (tltest-reach-mark-literal-name session names string-id)
                names))]
          [_ names])]
      [_ names])
    names))

(define (tltest-reach-mark-expr
  [session : cis.InternStructuralSessionHandle]
  [node-id : i64]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  ;; The arms below mark names, the runtime helpers calls and closures need,
  ;; and the read for-owned slots; every other variant's children are marked
  ;; through the AstExpr child list.
  (match (ast.ast-node-get node-id)
    [(Var name) (tltest-reach-mark-source-name session names name)]
    [(Call func args)
      (let
        [called-names : tltest_name_map.Map
          (tltest-reach-mark-expr
            session
            func
            (tltest-reach-mark-expr-var-literal session func (& args) names))]
        [runtime-names : tltest_name_map.Map
          (match (ast.ast-expr-unspan (& (ast.ast-node-get func)))
            [(Var name)
              (tltest-reach-mark-lowered-runtime-for-call
                session
                name
                called-names)]
            [_ called-names])]
        (tltest-reach-mark-expr-list session args runtime-names))]
    [(Lambda _)
      (tltest-reach-mark-children
        session
        node-id
        (tltest-reach-mark-string-snapshot-runtime names))]
    [(or (WithEscape _ _) (WithScratch _))
      (tltest-reach-mark-children
        session
        node-id
        (tltest-reach-mark-clone-out-hooks
          (tltest-reach-mark-string-snapshot-runtime names)))]
    [(ForOwnedState payload)
      (tltest-reach-mark-expr
        session
        (ast.ast-for-owned-state-body (& payload))
        (tltest-reach-mark-expr
          session
          (ast.ast-for-owned-state-source (& payload))
          names))]
    [(ForOwnedStep payload)
      (let
        [source : i64 (ast.ast-for-owned-step-source-name (& payload))]
        [index : i64 (ast.ast-for-owned-step-index-name (& payload))]
        [expected-type : i64 (ast.ast-for-owned-step-expected-type (& payload))]
        [done : i64 (ast.ast-for-owned-step-done-name (& payload))]
        [body : i64 (ast.ast-for-owned-step-body (& payload))]
        (tltest-reach-mark-expr
          session
          body
          (tltest-reach-mark-expr
            session
            done
            (if (>= expected-type 0)
              (tltest-reach-mark-expr
                session
                expected-type
                (tltest-reach-mark-expr
                  session
                  index
                  (tltest-reach-mark-expr session source names)))
              (tltest-reach-mark-expr
                session
                index
                (tltest-reach-mark-expr session source names))))))]
    [(Set name value)
      (tltest-reach-mark-expr
        session
        value
        (tltest-reach-mark-source-name session names name))]
    [_ (tltest-reach-mark-children session node-id names)]))

(define (tltest-reach-mark-tests
  [session : cis.InternStructuralSessionHandle]
  [tests : (& (__tl_dyn-array InlineTest))]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (let
    [result : tltest_name_map.Map names]
    [count : i64 (array-length tests)]
    (for [i (iterator.range 0 count)]
      (let
        [body : i64
          (match (& (array-ref tests i))
            [(Case _ _ _ _ _ b _ _ _ _ _ _) b])]
        (set! result (tltest-reach-mark-expr session body result))))
    result))

(define (tltest-runtime-string-helper-impl-name-id? [name-id : i64])
  (:cold) : bool
  (or
    (= name-id cbi.compiler-builtin-id-runtime-int-to-string)
    (= name-id cbi.compiler-builtin-id-runtime-substring)
    (= name-id cbi.compiler-builtin-id-runtime-str-view)
    (= name-id cbi.compiler-builtin-id-string-concat)
    (= name-id cbi.compiler-builtin-id-runtime-string-concat3)
    (= name-id cbi.compiler-builtin-id-runtime-string-concat4)
    (= name-id cbi.compiler-builtin-id-runtime-string-concat5)
    (= name-id cbi.compiler-builtin-id-eq)))

(define (tltest-reach-mark-runtime-helper-root
  [decl : ast.AstDecl]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (match decl
    [(or (DefFn _ name _ _ _ _) (Extern _ name _ _ _))
      (if (tltest-runtime-string-helper-impl-name-id? name)
        (tltest-reach-mark-name-id names name)
        names)]
    [(Unsafe inner-box)
      (let
        [inner : ast.AstDecl (deref inner-box)]
        (tltest-reach-mark-runtime-helper-root inner names))]
    [_ names]))

(define (tltest-reach-mark-runtime-helper-roots
  [decls : (& ast.AstDeclList)]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (let
    [result : tltest_name_map.Map names]
    [count : i64 (ast.ast-decl-list-len decls)]
    (for [i (iterator.range 0 count)]
      (let
        [decl : ast.AstDecl
          (ast.ast-decl-list-get
            decls
            i
            (ast.ast-decl-module-id cbi.compiler-builtin-id-fix-empty))]
        (set! result (tltest-reach-mark-runtime-helper-root decl result))))
    result))

(define (tltest-reach-mark-test-harness-runtime [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (tltest-reach-mark-name-id
    (tltest-reach-mark-name-id
      (tltest-reach-mark-name-id
        (tltest-reach-mark-name-id
          (tltest-reach-mark-name-id
            (tltest-reach-mark-name-id
              (tltest-reach-mark-name-id
                (tltest-reach-mark-name-id
                  names
                  (tltest-runtime-suite-output-id))
                (ci.intern "runtime-test-seal-output!"))
              (ci.intern "runtime-test-output-byte-count"))
            (ci.intern "runtime-test-output-exceeded?"))
          (tltest-runtime-suite-begin-id))
        (tltest-runtime-case-begin-id))
      (tltest-runtime-case-finish-id))
    (tltest-runtime-suite-finish-id)))

(define (tltest-reach-mark-struct-cleanup
  [cleanup : ast.AstStructCleanup]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (match cleanup
    [(Fn name)
      (tltest-reach-mark-name-id names (ci.intern-syntax-id-value name))]
    [(No) names]))

(define (tltest-reach-mark-enum-cleanup
  [cleanup : ast.AstEnumCleanup]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (match cleanup
    [(Fn name)
      (tltest-reach-mark-name-id names (ci.intern-syntax-id-value name))]
    [(No) names]))

(define (tltest-reach-mark-field-cleanup
  [cleanup : ast.AstFieldCleanup]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (match cleanup
    [(Fn name)
      (tltest-reach-mark-name-id names (ci.intern-syntax-id-value name))]
    [_ names]))

(define (tltest-reach-mark-field-cleanups
  [fields : ast.AstFieldDefList]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (for [index (iterator.range 0 (ast.ast-field-def-list-len (& fields)))]
    (match (ast.ast-field-def-list-get
      (& fields)
      index
      (ast.ast-field-def-fallback))
      [(Def _ _ cleanup _)
        (set! names (tltest-reach-mark-field-cleanup cleanup names))]))
  names)

(define (tltest-reach-mark-variant-payload-cleanups
  [cleanups : ast.AstVariantPayloadCleanupList]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (for [index
    (iterator.range 0 (ast.ast-variant-payload-cleanup-list-len (& cleanups)))]
    (match (ast.ast-variant-payload-cleanup-list-get
      (& cleanups)
      index
      (ast.ast-variant-payload-cleanup-fallback))
      [(Fn name)
        (set!
          names
          (tltest-reach-mark-name-id names (ci.intern-syntax-id-value name)))]
      [_ unit]))
  names)

(define (tltest-reach-mark-variant-cleanups
  [variants : ast.AstVariantDefList]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (for [index (iterator.range 0 (ast.ast-variant-def-list-len (& variants)))]
    (match (ast.ast-variant-def-list-get
      (& variants)
      index
      (ast.ast-variant-def-fallback))
      [(Def _ _ cleanups)
        (set! names (tltest-reach-mark-variant-payload-cleanups cleanups names))]))
  names)

(define (tltest-reach-mark-decl
  [session : cis.InternStructuralSessionHandle]
  [decl : ast.AstDecl]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (match decl
    [(Def decl-meta name _ expr)
      (if (tltest-reachable-name-marked? session names name)
        (tltest-reach-mark-expr session expr names)
        names)]
    [(DefFn decl-meta name _ _ body metadata)
      (match (ast.ast-fn-metadata-export (& metadata))
        [(Export _)
          (tltest-reach-mark-expr
            session
            body
            (tltest-reach-mark-name-id names name))]
        [(No)
          (if (tltest-reachable-name-marked? session names name)
            (tltest-reach-mark-expr session body names)
            (if (or
              (and
                (tltest-reachable-name-marked?
                  session
                  names
                  (ci.intern "__tl-clone-out"))
                (string.is-string-prefix-at (& (ci.intern-str name)) "clone-" 0))
              (and
                (tltest-reachable-name-marked?
                  session
                  names
                  (ci.intern "__tl-owner-eq-hash"))
                (tltest-owner-eq-hash-hook-name? name)))
              (tltest-reach-mark-expr
                session
                body
                (tltest-reach-mark-name-id names name))
              names))])]
    [(DefDispatch _ _ variants)
      ;; Dispatch declarations survive harness pruning even when uncalled.
      ;; Typechecking needs every variant; the fixpoint follows their bodies.
      (let
        [result : tltest_name_map.Map names]
        [index : i64 0]
        (while (< index (ast.ast-dispatch-variant-list-len (& variants)))
          (match (ast.ast-dispatch-variant-list-get
            (& variants)
            index
            (ast.ast-dispatch-variant-fallback))
            [(Variant _ name)
              (set! result (tltest-reach-mark-source-name session result name))])
          (+= index 1))
        result)]
    ;; Selected imports are retained even when no selected test uses them.
    ;; Keep their targets and let the fixpoint follow initializer/body deps.
    [(Import _ (Spec (ModuleItem item) _ _ _ _))
      (tltest-reach-mark-name-id names item)]
    ;; A top-level declaration macro call stays unexpanded here and is always
    ;; kept (tltest-reachable-runtime-decl?). Its arguments are the caller's
    ;; references: a constant named only by `(gen-slots first ...)` must survive
    ;; pruning, or the expansion reads an unbound name.
    ;; A generated-module import such as `(eq.eq T)`, `(hash.hash T)` or a
    ;; collection family, and a declaration macro call such as
    ;; `(hash.gen T)` or `(eq.gen T)`, resolve nominal owner hooks by
    ;; module-value reflection during expansion, after pruning.
    [(or (Import _ (Spec (Macro body _) _ _ _ _))
         (Import _ (Spec (MacroDecls body _) _ _ _ _)))
      (tltest-reach-mark-expr
        session
        body
        (tltest-reach-mark-clone-out-hooks
          (tltest-reach-mark-owner-eq-hash-hooks names)))]
    [(DefMacro _ _ _ _ body) (tltest-reach-mark-expr session body names)]
    [(Unsafe inner-box)
      (let
        [inner : ast.AstDecl (deref inner-box)]
        (tltest-reach-mark-decl session inner names))]
    [(or (DefStruct _ _ _ cleanup fields)
         (DefStructLifetimes _ _ _ _ cleanup fields))
      (tltest-reach-mark-field-cleanups
        fields
        (tltest-reach-mark-struct-cleanup cleanup names))]
    [(or (DefEnum _ _ cleanup variants)
         (DefEnumLifetimes _ _ _ cleanup variants))
      (tltest-reach-mark-variant-cleanups
        variants
        (tltest-reach-mark-enum-cleanup cleanup names))]
    [_ names]))

(define (tltest-reach-mark-decls-from
  [session : cis.InternStructuralSessionHandle]
  [decls : (& ast.AstDeclList)]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (let
    [result : tltest_name_map.Map names]
    [count : i64 (ast.ast-decl-list-len decls)]
    (for [i (iterator.range 0 count)]
      (let
        [decl : ast.AstDecl
          (ast.ast-decl-list-get
            decls
            i
            (ast.ast-decl-module-id cbi.compiler-builtin-id-fix-empty))]
        (set! result (tltest-reach-mark-decl session decl result))))
    result))

;; Iterate the reachability marker to a fixpoint. The reachable-name set only
;; ever grows (marking is monotonic and dedup'd), so a pass that adds no new
;; names means we have converged and can stop. `fuel` (the decl count) stays as
;; a safety bound, but convergence normally takes only a handful of passes
;; rather than `fuel` full-program walks.
(define (tltest-reach-fixed
  [session : cis.InternStructuralSessionHandle]
  [decls : (& ast.AstDeclList)]
  [fuel : i64]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (let
    [remaining : i64 fuel]
    [result : tltest_name_map.Map names]
    [done : bool false]
    (while (and (not done) (> remaining 0))
      (let
        [before : i64 (tltest_name_map.len (& result))]
        (set! result (tltest-reach-mark-decls-from session decls result))
        (if (= (tltest_name_map.len (& result)) before)
          (set! done true)
          (-= remaining 1))))
    result))

(define (tltest-reachable-names
  [session : cis.InternStructuralSessionHandle]
  [decls : (& ast.AstDeclList)]
  [tests : (& (__tl_dyn-array InlineTest))])
  (:cold) : tltest_name_map.Map
  (let
    [decl-count : i64 (ast.ast-decl-list-len decls)]
    (tltest-reach-fixed
      session
      decls
      decl-count
      (tltest-reach-mark-runtime-helper-roots
        decls
        (tltest-reach-mark-test-harness-runtime
          (tltest-reach-mark-tests
            session
            tests
            (tltest_name_map.with-capacity 64)))))))

(define (tltest-reachable-runtime-decl?
  [session : cis.InternStructuralSessionHandle]
  [decl : (& ast.AstDecl)]
  [names : (& names tltest_name_map.Map)])
  (:cold) : bool
  (match decl
    [(or (Def _ name _ _) (Extern _ name _ _ _))
      (tltest-reachable-name-marked? session names name)]
    [(DefFn _ name _ _ _ metadata)
      (match (ast.ast-fn-metadata-export metadata)
        [(Export _) true]
        [(No) (tltest-reachable-name-marked? session names name)])]
    [(DefMacro _ _ _ _ _) true]
    [(Unsafe inner-box)
      (tltest-reachable-runtime-decl? session inner-box names)]
    [_ true]))

;; Keep every TLI-hydrated `Extern` across harness pruning: prebuilt `.tlci`
;; macros do not carry source AST bodies for reachability scanning, so their
;; expansions can reference any stdlib or prebuilt-package extern. Hydrated
;; externs carry no bodies, so keeping them adds no lowering or codegen work.
(define (tltest-tli-hydrated-extern-decl?
  [decl : (& ast.AstDecl)]
  [decl-path : (& decl-path str)]
  [decl-owner-id : i64]
  [decl-prov-id : i64])
  (:cold) : bool
  (match decl
    [(Extern _ _ _ meta-box _)
      (or
        (source_text.starts-with? decl-path "<tli-stdlib>:")
        (and
          (>= decl-prov-id 0)
          (source_text.starts-with?
            (& (ci.intern-str decl-prov-id))
            "<tli-stdlib>:"))
        (and
          (>= decl-owner-id 0)
          (compiler_load.compiler-load-tli-has-module?
            (& (ci.intern-str decl-owner-id))))
        (match meta-box
          [(Metadata abi _ _ _ _)
            (match abi
              [(TypeLisp) true]
              [_ false])]))]
    [(Unsafe inner-box)
      (tltest-tli-hydrated-extern-decl?
        inner-box
        decl-path
        decl-owner-id
        decl-prov-id)]
    [_ false]))

(define (tltest-prune-runtime-decls-in
  [session : cis.InternStructuralSessionHandle]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [target-path : (& target-path str)]
  [keep-all-generated? : bool]
  [names : (& tltest_name_map.Map)]
  [out-decls : ast.AstDeclList]
  [out-paths : ast.AstDeclPathList])
  (:cold) : InlineRuntimeDecls
  (let
    [cur-decls : ast.AstDeclList decls]
    [cur-paths : ast.AstDeclPathList paths]
    [result-decls : ast.AstDeclList out-decls]
    [result-paths : ast.AstDeclPathList out-paths]
    [origins : parser.CompilerParseDeclOriginAliasVec
      (parser.compiler-parse-decl-origin-alias-vec-with-capacity
        (ast.ast-decl-list-len (& cur-decls)))]
    [done : bool false]
    (while (not done)
      (match (ast.ast-decl-list-step cur-decls)
        [(Nil) (set! done true)]
        [(Cons decl rest)
          (match (ast.ast-decl-path-list-step cur-paths)
            [(Nil)
              (set! cur-decls rest)
              (set! cur-paths (ast.ast-decl-path-list-new))]
            [(Cons decl-path path-rest)
              (let
                [decl-owner-id : i64
                  (ast.ast-decl-path-list-owner-id
                    (& cur-paths)
                    0
                    cbi.compiler-builtin-id-fix-empty)]
                [decl-prov-id : i64
                  (ast.ast-decl-path-list-provenance-id
                    (& cur-paths)
                    0
                    decl-owner-id)]
                ;; Keep imported generated helpers: macro-expanded bodies can
                ;; reference them in ways the lightweight source reachability walk
                ;; cannot always see. Local generated helpers and ordinary imported
                ;; functions/values still go through reachability pruning so tiny
                ;; inline harnesses stay small. In combined mode any file in the
                ;; chunk may also be imported by another file in the chunk.
                (when
                  (or
                    (tltest-reachable-runtime-decl? session (& decl) names)
                    (tltest-tli-hydrated-extern-decl?
                      (& decl)
                      (& decl-path)
                      decl-owner-id
                      decl-prov-id)
                    (and
                      (or
                        keep-all-generated?
                        (not
                          (tltest-owned-test-path? target-path (& decl-path))))
                      (tltest-generated-comptime-decl? (& decl))))
                  (parser.compiler-parse-decl-origin-alias-vec-push-key-slot!
                    (&mut origins)
                    (ast.ast-decl-list-len (& result-decls))
                    1
                    (parser.compiler-parse-decl-list-storage-key (& cur-decls))
                    cur-decls.offset
                    (& decl)
                    false)
                  (ast.ast-decl-list-push (&mut result-decls) decl)
                  (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                    (&mut result-paths)
                    decl-path
                    decl-owner-id
                    decl-prov-id))
                (set! cur-decls rest)
                (set! cur-paths path-rest))])]))
    (parser.compiler-parse-decl-origin-alias-vec-register!
      (& result-decls)
      (& origins))
    (Decls result-decls result-paths)))

(define (tltest-prune-runtime-decls
  [session : cis.InternStructuralSessionHandle]
  [source : (& source str)]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [tests : (& (__tl_dyn-array InlineTest))])
  (:cold) : InlineRuntimeDecls
  (let
    [names : tltest_name_map.Map
      (tltest-reachable-names session (& decls) tests)]
    (tltest-prune-runtime-decls-in
      session
      decls
      paths
      (& (compiler_load.compiler-load-normalize-path source))
      false
      (& names)
      (ast.ast-decl-list-new)
      (ast.ast-decl-path-list-new))))

(define (tltest-build-file-harness
  [source : (& str)]
  [decls : (& ast.AstDeclList)]
  [paths : (& ast.AstDeclPathList)]
  [invocation : (& TestInvocation)]
  [executable? : bool])
  (:cold) : InlineHarness
  (let
    [session : cis.InternStructuralSessionHandle
      (tltest-active-structural-session)]
    (match (tltest-collect-file source decls paths invocation)
      [(Collect runtime-decls runtime-paths tests)
        (match (tltest-prune-runtime-decls
          session
          source
          runtime-decls
          runtime-paths
          (& tests))
          [(Decls pruned-decls pruned-paths)
            (let
              [count : i64 (array-length tests)]
              (Harness
                (ast.ast-program
                  (compiler_load.compiler-load-decl-list-append
                    (& pruned-decls)
                    (& (tltest-generated-test-decls (& tests) executable?))))
                (compiler_load.compiler-load-decl-path-list-append
                  (& pruned-paths)
                  (&
                    (tltest-generated-test-paths (string.copy source) (& tests))))
                count
                tests))])])))

;; Standalone tltest runs serially. Keep the active-session capture at this
;; outer adapter; every reachability predicate below it receives and validates
;; the resulting explicit capability.
(define (tltest-active-structural-session)
  (:cold) : cis.InternStructuralSessionHandle
  (cis.intern-structural-session-handle-from-source-names
    (ci.intern-source-name-session-capture-active-handle)))

(define (tltest-inline-typecheck-program
  [decls : ast.AstDeclList]
  [tests : (& (__tl_dyn-array InlineTest))])
  (:cold) : ast.AstProgram
  (ast.ast-program
    (compiler_load.compiler-load-decl-list-append
      (& decls)
      (& (tltest-generated-typecheck-decls tests)))))

(define (tltest-inline-typecheck-paths
  [paths : ast.AstDeclPathList]
  [tests : (& tests (__tl_dyn-array InlineTest))])
  (:cold) : ast.AstDeclPathList
  (compiler_load.compiler-load-decl-path-list-append
    (& paths)
    (& (tltest-generated-typecheck-paths tests))))

(define (tltest-prepare-check-program
  [source : (& source str)]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [track-unsafe? : bool])
  (:cold) : compiler_check_core.CompilerCheckLoadedProgram
  (match (tltest-collect-file
    source
    (& decls)
    (& paths)
    (&
      (tltest-invocation-with-paths
        (compiler_load.compiler-load-active-invocation-paths))))
    [(Collect runtime-decls runtime-paths tests)
      (let
        [checked-paths : ast.AstDeclPathList
          (tltest-inline-typecheck-paths runtime-paths (& tests))]
        [test-functions : tc_core.TcUnusedUnsafeExcludedFunctions
          (if (and track-unsafe? (> (array-length tests) 0))
            (let
              [index-by-name : tltest_name_map.Map
                (tltest_name_map.with-capacity (* 2 (array-length tests)))]
              (for [index (iterator.range 0 (array-length tests))]
                (match (& (array-ref tests index))
                  [(Case _ _ _ _ _ _ _ private-id _ _ _ _)
                    (tltest_name_map.insert-ref!
                      (&mut index-by-name)
                      private-id
                      1)]))
              (tc_core.TcUnusedUnsafeExcludedFunctions.Some index-by-name))
            tc_core.TcUnusedUnsafeExcludedFunctions.None)]
        (compiler_check_core.CompilerCheckLoadedProgram
          (compiler_load.compiler-load-decl-list-append
            (& runtime-decls)
            (& (tltest-generated-typecheck-decls (& tests))))
          checked-paths
          test-functions))]))

(defenum ResultTlTestInlineCheck
  (:must-use)
  (Ok)
  (Err String))

(define (tltest-inline-typecheck-loaded-result
  [source : String]
  [diagnostic-source : TlTestDiagnosticSource]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [roots : cli_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [cache-scope-prefix : String]
  [invocation : (& TestInvocation)])
  (:cold) : ResultTlTestInlineCheck
  (match (tltest-collect-file source (& decls) (& paths) invocation)
    [(Collect runtime-decls runtime-paths tests)
      (let
        [count : i64 (array-length tests)]
        (if (= count 0)
          (ResultTlTestInlineCheck.Ok)
          (match (tltest-prune-runtime-decls
            (tltest-active-structural-session)
            source
            runtime-decls
            runtime-paths
            (& tests))
            [(Decls pruned-decls pruned-paths)
              (let
                [cache-scope : String
                  (compiler_load.compiler-load-prelude-cache-key
                    cache-scope-prefix
                    (& roots)
                    cfgs)]
                (match (compiler_typecheck_api.typecheck-compiler-program-with-paths-cache
                  (tltest-inline-typecheck-program pruned-decls (& tests))
                  (tltest-inline-typecheck-paths pruned-paths (& tests))
                  roots
                  cfgs
                  cache-scope)
                  [(ResultCompilerTypecheck.Ok _) (ResultTlTestInlineCheck.Ok)]
                  [(ResultCompilerTypecheck.Err diag)
                    (ResultTlTestInlineCheck.Err
                      (if (events.machine?)
                        (begin
                          (driver.compiler-driver-emit-diagnostics!
                            (& (__tl-box-place diag)))
                          "")
                        (tltest-render-source-diagnostic
                          source
                          diagnostic-source
                          (cdiag.compiler-diagnostic-list-first (deref diag)))))]))])))]))

(define (tltest-inline-typecheck-loaded
  [source : String]
  [diagnostic-source : TlTestDiagnosticSource]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [roots : cli_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [cache-scope-prefix : String]
  [invocation : (& TestInvocation)])
  (:cold) : i64
  (match (tltest-inline-typecheck-loaded-result
    source
    diagnostic-source
    decls
    paths
    roots
    cfgs
    cache-scope-prefix
    invocation)
    [(ResultTlTestInlineCheck.Ok) 0]
    [(ResultTlTestInlineCheck.Err message)
      (events.report-error message)
      1]))

(define (tltest-inline-stdlib-source?
  [source : (& source str)]
  [roots : cli_svec.Vec]) : bool
  (let
    [normalized : String (compiler_load.compiler-load-normalize-path source)]
    [stdlib-path : String
      (if (compiler_load.compiler-load-stdlib-import? normalized)
        normalized
        (compiler_load.compiler-load-stdlib-owned-path-from-roots
          normalized
          (& roots)))]
    (compiler_load.compiler-load-stdlib-import? stdlib-path)))

(define (tltest-inline-clear-load-only-caches!) : unit
  (compiler_load.compiler-load-program-cache-clear!)
  (compiler_load.compiler-load-runtime-prelude-cache-clear!)
  (tc_core.tc-prefix-snapshot-cache-clear!))

(define (tltest-inline-clear-load-caches!) : unit
  (tltest-inline-clear-load-only-caches!)
  (driver.compiler-driver-reset-analysis-state!))

(define (tltest-inline-reset-load-state!)
  (:cold) : unit
  ;; Inline preflight runs after ordinary check/doctest phases in some CLI
  ;; commands. Drop cached loaded ASTs so the test-cfg load cannot reuse decl
  ;; nodes owned by a previous phase. Reset AST/type pools between package
  ;; sources to keep large packages bounded, but keep interns live because
  ;; callers may have already constructed cfg maps and path strings.
  (tltest-inline-clear-load-caches!)
  (compiler_load.compiler-load-session-reset-pools!)
  (driver.compiler-driver-reset-analysis-state!))

(define (tltest-inline-typecheck-file-with-cfg-result
  [source : String]
  [roots : cli_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [cache-scope-prefix : String]) : ResultTlTestInlineCheck
  (if (or
    (tltest-inline-stdlib-source? source (cli_svec.clone-vec (& roots)))
    (not (tltest-readable-source-has-inline-tests? (& source))))
    (ResultTlTestInlineCheck.Ok)
    (let
      [test-cfgs : sym_i64_env.SymI64Env
        (cfg_core.compiler-cfg-enable cfgs "test")]
      [legacy-roots : cli_svec.Vec (cli_svec.clone-vec (& roots))]
      (tltest-inline-reset-load-state!)
      ;; Check against the prebuilt stdlib catalog, opened as `typelisp test`
      ;; opens it, instead of typechecking the whole stdlib from source.
      (match (tltest-open-stdlib-tli-for-session!
        (& source)
        true
        (compiler_check_core.compiler-check-target-from-cfgs test-cfgs)
        (& roots)
        test-cfgs
        1
        false)
        [(Err tli-msg)
          (compiler_load.compiler-load-tli-release!)
          (ResultTlTestInlineCheck.Err
            (cdiag.compiler-diagnostic-tool-message (ToolDiscovery) tli-msg))]
        [(Ok)
          (let
            [result : ResultTlTestInlineCheck
              (match (driver.compiler-driver-load-file-with-runtime
                (string.copy (& source))
                legacy-roots
                test-cfgs)
                [(Ok decls paths _ _)
                  (tltest-inline-typecheck-loaded-result
                    (string.copy (& source))
                    (tltest-diagnostic-source source (& decls) (& paths))
                    decls
                    paths
                    roots
                    test-cfgs
                    cache-scope-prefix
                    (& (tltest-invocation)))]
                [(Err diag)
                  (ResultTlTestInlineCheck.Err
                    (driver.compiler-driver-emit-or-render-source-diagnostic
                      (tltest-diagnostic-with-source-fallback
                        source
                        (deref diag))))])]
            (compiler_load.compiler-load-tli-release!)
            result)]))))

(define (tltest-inline-typecheck-file-with-cfg
  [source : String]
  [roots : cli_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [cache-scope-prefix : String]) : i64
  (match (tltest-inline-typecheck-file-with-cfg-result
    source
    roots
    cfgs
    cache-scope-prefix)
    [(ResultTlTestInlineCheck.Ok) 0]
    [(ResultTlTestInlineCheck.Err message)
      (events.report-error message)
      1]))

;; `stdlib.tli` is built without `--cfg test`. Strip `test` only when opening
;; the stdlib catalog so non-stdlib tests hydrate prebuilt stdlib while keeping
;; `--cfg test` active for the test files themselves.
(define (tltest-stdlib-tli-cfgs [cfgs : sym_i64_env.SymI64Env])
  (:cold) : sym_i64_env.SymI64Env
  (cfg_core.compiler-cfg-remove-id cfgs (ci.intern "test")))

;; Auto-disable prebuilt stdlib when testing files inside `stdlib/`, or files
;; whose local stdlib tree (#2623) has a `stdlib/` of its own, so stdlib
;; `(cfg test ...)` items and inline tests always compile from source. A local
;; stdlib source loaded with `--cfg test` may call test-only items of a module
;; the catalog would otherwise serve without them.
(define (tltest-stdlib-source-path? [path : (& path str)])
  (:cold) : bool
  (let
    [norm : String (compiler_load.compiler-load-normalize-path path)]
    (or
      (compiler_load.compiler-load-stdlib-import? (& norm))
      (string.contains (& norm) "/stdlib/")
      (string.contains (& norm) "\\stdlib\\")
      (tltest-local-stdlib-tree? (& norm)))))

(define (tltest-local-stdlib-tree? [path : (& path str)])
  (:cold) : bool
  (let
    [tree : String
      (compiler_load.compiler-load-local-stdlib-tree
        (& (compiler_load.compiler-load-dirname path)))]
    [probe : fs.FsFileMetadataProbe
      (fs.file-metadata-probe
        (&
          (compiler_load.compiler-load-join-root-path
            tree
            (string.copy "stdlib"))))]
    (and
      (= probe.status io.io-status-ok)
      (= probe.kind fs.fs-file-kind-directory-code))))

(define (tltest-any-stdlib-source-path? [paths : (& cli_svec.Vec)])
  (:cold) : bool
  (let
    [count : i64 (cli_svec.len paths)]
    [found : bool false]
    [i : i64 0]
    (while (and (not found) (< i count))
      (let
        [path : String (cli_svec.get paths i "")]
        (when (tltest-stdlib-source-path? (& path)) (set! found true)))
      (+= i 1))
    found))

(define (tltest-open-stdlib-tli-for-session!
  [entry-path : (& str)]
  [allow-prebuilt : bool]
  [target : target_cfg.CompilerTargetCfg]
  [stdlib-roots : (& cli_svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]
  [opt-level : i64]
  [require-archive : bool])
  (:cold) : tli_cli.ResultTliCatalogOpen
  (let
    [load-state : compiler_load.CompilerLoadSessionState
      (compiler_load.compiler-load-serial-test-session-state)]
    (if (and allow-prebuilt (not (tltest-stdlib-source-path? entry-path)))
      (driver.compiler-driver-open-tli-catalog-for-session!
        (& load-state)
        entry-path
        target
        stdlib-roots
        (tltest-stdlib-tli-cfgs cfgs)
        opt-level
        require-archive)
      (begin
        (driver.compiler-driver-clear-last-hydrated-archive-path!)
        (compiler_load.compiler-load-session-state-tli-release! (& load-state))
        tli_cli.ResultTliCatalogOpen.Ok))))

(define (tltest-hydrate-and-finish-tli-serial!
  [program : ir.CompilerIrProgram]
  [opt-level : i64])
  (:cold) : ir.CompilerIrProgram
  (let
    [load-state : compiler_load.CompilerLoadSessionState
      (compiler_load.compiler-load-serial-test-session-state)]
    [hydrated : ir.CompilerIrProgram
      (driver.compiler-driver-hydrate-tli-compact-ir!
        (& load-state)
        (ast.ast-node-pool-reader-context-current)
        program
        opt-level)]
    (driver.compiler-driver-finish-tli-hydrated-serial-session!)
    hydrated))

(define (tltest-package-open-tli-and-deps!
  [entry-path : (& str)]
  [target : target_cfg.CompilerTargetCfg]
  [stdlib-roots : (& cli_svec.Vec)]
  [manifest-dir : (& str)]
  [deps : (& compiler_load.CompilerPkgDeps)]
  [cfgs : sym_i64_env.SymI64Env]
  [graph-cfgs : sym_i64_env.SymI64Env]
  [graph-roots : (& cli_svec.Vec)]
  [opt-level : i64]
  [require-archive : bool])
  (:cold) : tli_cli.ResultTliPackageCatalogOpen
  (compiler_dependency_tlci.compiler-dependency-tlci-prepare-deps!
    (compiler_load.compiler-load-serial-test-session-state)
    (string.copy manifest-dir)
    (compiler_load.clone-compiler-pkg-deps deps))
  (match (tltest-open-stdlib-tli-for-session!
    entry-path
    true
    target
    stdlib-roots
    cfgs
    opt-level
    require-archive)
    [(Err tli-msg)
      (Err
        (box
          (cdiag.compiler-diagnostic-tool
            ToolDiscovery
            (cdiag.compiler-diagnostic-at-start
              (string.copy entry-path)
              tli-msg))))]
    [(Ok)
      (tli_cli.tli-open-transitive-package-deps-diagnostic-for-session!
        (& (compiler_load.compiler-load-serial-test-session-state))
        manifest-dir
        deps
        target
        graph-cfgs
        graph-roots
        require-archive)]))

(define (tltest-package-release-tli-and-deps!)
  (:cold) : unit
  (let
    [load-state : compiler_load.CompilerLoadSessionState
      (compiler_load.compiler-load-serial-test-session-state)]
    (cfg
      dependency-tlci-verification
      (compiler_dependency_tlci.compiler-dependency-tlci-verification-record!
        (compiler_load.compiler-load-serial-test-session-state)
        "runtime-finished"
        -1))
    (compiler_load.compiler-load-tli-release!)
    (match (compiler_load.compiler-load-session-state-dependency-catalog-release!
      load-state)
      [(Ok) unit]
      [(Err _) unit])))

(define (tltest-inline-typecheck-package-source-with-cfg
  [source : (& str)]
  [roots : (& cli_svec.Vec)]
  [manifest-dir : (& str)]
  [package-owner : (& str)]
  [deps : (& compiler_load.CompilerPkgDeps)]
  [cfgs : sym_i64_env.SymI64Env]
  [graph-cfgs : sym_i64_env.SymI64Env]
  [graph-roots : (& cli_svec.Vec)]
  [cache-scope-prefix : (& str)]
  [invocation : (& TestInvocation)])
  (:cold) : i64
  (let
    [test-cfgs : sym_i64_env.SymI64Env
      (cfg_core.compiler-cfg-enable cfgs "test")]
    [legacy-roots : cli_svec.Vec (cli_svec.clone-vec roots)]
    (match (tltest-package-open-tli-and-deps!
      source
      (compiler_check_core.compiler-check-target-from-cfgs test-cfgs)
      (& legacy-roots)
      manifest-dir
      deps
      test-cfgs
      graph-cfgs
      graph-roots
      1
      false)
      [(Err diag)
        (tltest-package-release-tli-and-deps!)
        (io.print-error
          (compiler_load.compiler-load-render-package-diagnostic (deref diag)))
        1]
      [(Ok)
        (let
          [status : i64
            (match (driver.compiler-driver-load-package-file-with-runtime-owned-cfg
              (string.copy source)
              (cli_svec.clone-vec (& legacy-roots))
              (string.copy manifest-dir)
              (string.copy package-owner)
              (compiler_load.clone-compiler-pkg-deps deps)
              true
              test-cfgs)
              [(Ok decls paths _ _)
                (tltest-inline-typecheck-loaded
                  (compiler_load.compiler-load-package-owned-path
                    (string.copy package-owner)
                    manifest-dir
                    (& legacy-roots)
                    (string.copy source))
                  (tltest-diagnostic-source
                    (string.copy source)
                    (& decls)
                    (& paths))
                  decls
                  paths
                  (cli_svec.clone-vec roots)
                  test-cfgs
                  (string.copy cache-scope-prefix)
                  invocation)]
              [(Err diag)
                (events.report-error
                  (driver.compiler-driver-emit-or-render-source-diagnostic
                    (tltest-diagnostic-with-source-fallback
                      (string.copy source)
                      (deref diag))))
                1])]
          (tltest-package-release-tli-and-deps!)
          status)])))

(define (tltest-inline-typecheck-package-source-scoped
  [source : (& str)]
  [roots : (& cli_svec.Vec)]
  [manifest-dir : (& str)]
  [package-owner : (& str)]
  [deps : (& compiler_load.CompilerPkgDeps)]
  [cfg-names : (& cfg_core.CompilerCfgSnapshot)]
  [graph-cfg-names : (& cfg_core.CompilerCfgSnapshot)]
  [graph-roots : (& cli_svec.Vec)]
  [cache-scope-prefix : (& str)]
  [invocation : (& TestInvocation)])
  (:cold) : i64
  (let
    [home : arena.Arena (arena.current)]
    (with-scratch
      (tltest-inline-clear-load-only-caches!)
      (unsafe
        ;; unsafe: installs the global load session; replaced before this arena ends
        (driver.compiler-driver-reset-file-state!))
      (unsafe
        ;; unsafe: resets the global persistent intern arena
        (ci.intern-persistent-arena-reset!))
      (unsafe
        ;; unsafe: releases the global token buffers; they keep no allocation of this arena
        (compiler_load.compiler-load-transfer-frontend-handoff!))
      (let
        [pools : ast.AstNodePoolContext
          (driver.compiler-driver-state-new-checked-lower-pools)]
        [_install : unit
          (unsafe
            (ast.ast-node-pool-context-install! pools))]
        [status : i64
          (unsafe
            ;; unsafe: interned names live in the persistent intern arena, not this one
            (tltest-inline-typecheck-package-source-with-cfg
              source
              roots
              manifest-dir
              package-owner
              deps
              (cfg_core.compiler-cfg-snapshot-to-env cfg-names)
              (cfg_core.compiler-cfg-snapshot-to-env graph-cfg-names)
              graph-roots
              cache-scope-prefix
              invocation))]
        [retired : ast.AstNodePoolContext
          (ast.ast-node-pool-context-capture-active)]
        ;; Retire all references before returning pool storage. Replacement
        ;; session/cache carriers must live outside the entry scratch arena.
        (in-arena
          home
          (tltest-inline-clear-load-only-caches!)
          (unsafe
            ;; unsafe: installs the global load session; replaced before this arena ends
            (driver.compiler-driver-reset-file-state!))
          (driver.compiler-driver-state-destroy-uncommitted-pools! retired)
          (unsafe
            ;; unsafe: resets the global persistent intern arena
            (ci.intern-persistent-arena-reset!))
          (unsafe
            ;; unsafe: releases the global token buffers; they keep no allocation of this arena
            (compiler_load.compiler-load-transfer-frontend-handoff!)))
        status))))

(define (tltest-inline-typecheck-package-sources-with-cfg
  [sources : cli_svec.Vec]
  [roots : cli_svec.Vec]
  [manifest-dir : String]
  [package-owner : String]
  [deps : compiler_load.CompilerPkgDeps]
  [cfgs : sym_i64_env.SymI64Env]
  [graph-cfgs : sym_i64_env.SymI64Env]
  [graph-roots : (& cli_svec.Vec)]
  [cache-scope-prefix : String])
  (:cold) : i64
  (let
    [count : i64 (cli_svec.len (& sources))]
    [cursor : i64 0]
    [invocation : TestInvocation (tltest-invocation)]
    [status : i64 0]
    [cfg-names : cfg_core.CompilerCfgSnapshot
      (cfg_core.compiler-cfg-snapshot-from-env cfgs)]
    [graph-cfg-names : cfg_core.CompilerCfgSnapshot
      (cfg_core.compiler-cfg-snapshot-from-env graph-cfgs)]
    (while (and (= status 0) (< cursor count))
      (let
        [source : String (cli_svec.get (& sources) cursor "")]
        (match (tltest-discover-inline-tests (& source))
          [(Readable found)
            (when
              found
              (set!
                status
                (tltest-inline-typecheck-package-source-scoped
                  (& source)
                  (& roots)
                  (& manifest-dir)
                  (& package-owner)
                  (& deps)
                  (& cfg-names)
                  (& graph-cfg-names)
                  graph-roots
                  (& cache-scope-prefix)
                  (& invocation))))]
          [(Unreadable)
            (events.report-error
              (driver.compiler-driver-emit-or-render-source-diagnostic
                (deref
                  (compiler_load.compiler-load-source-read-diagnostic
                    (& source)))))
            (set! status 1)])
        (if (= status 0)
          unit
          (io.print-error
            (str_cat.str-cat
              "test: package inline preflight failed: "
              source
              "\n")))
        (+= cursor 1)))
    (tltest-inline-clear-load-only-caches!)
    (driver.compiler-driver-reset-file-state!)
    status))

(define (tltest-graph-cfgs
  [target : target_cfg.CompilerTargetCfg]
  [invocation : (& TestInvocation)])
  (:cold) : sym_i64_env.SymI64Env
  (compiler_load.compiler-pkg-graph-cfgs
    target
    (& invocation.compiler.graph-cfgs)
    invocation.compiler.graph-debug))

(define (tltest-cfgs
  [backend-target : be_state.CompilerBackendTarget]
  [invocation : (& TestInvocation)])
  (:cold) : sym_i64_env.SymI64Env
  (cfg_core.compiler-cfg-enable
    (compiler_load.compiler-pkg-graph-cfgs
      (driver.compiler-driver-target-cfg-from-backend backend-target)
      (& invocation.compiler.cfgs)
      invocation.compiler.debug)
    "test"))

(define (tltest-check-only
  [source : String]
  [diagnostic-source : TlTestDiagnosticSource]
  [program : ast.AstProgram]
  [paths : ast.AstDeclPathList]
  [count : i64]
  [target : be_state.CompilerBackendTarget]
  [roots : cli_svec.Vec]
  [invocation : (& TestInvocation)])
  (:cold) : i64
  (let
    [cache-scope : String
      (compiler_load.compiler-load-prelude-cache-key
        "typecheck-prefix-test-cli"
        (& roots)
        (tltest-cfgs target invocation))]
    (match (compiler_typecheck_api.typecheck-compiler-program-with-paths-cache
      (tltest-program-with-print-runtime (& program) target)
      (tltest-paths-with-print-runtime target paths)
      roots
      (tltest-cfgs target invocation)
      cache-scope)
      [(ResultCompilerTypecheck.Ok _)
        (cli_option.cli-tool-write-report
          (str_cat.str-cat
            "TypeLisp test typecheck passed: "
            (string.int->string count)
            " test(s)\n"))
        0]
      [(ResultCompilerTypecheck.Err diag)
        (io.print-error
          (tltest-render-source-diagnostic
            source
            diagnostic-source
            (cdiag.compiler-diagnostic-list-first (deref diag))))
        1])))

(define (tltest-stderr-ends-with-newline? [text : String])
  (:cold) : bool
  (let
    [n : i64 (string.string-length text)]
    (if (= n 0)
      true
      (let
        [last : char (string.string-ref text (- n 1))]
        (or (= last '\n') (= last '\r'))))))

;; Code errors owned by harness compilation while preserving source diagnostics
;; produced earlier in the same pipeline.
(define (tltest-harness-compile-diagnostic [diag : cdiag.CompilerDiagnostic])
  (:cold) : cdiag.CompilerDiagnostic
  (match (cdiag.compiler-diagnostic-code (& diag))
    [(CompilerDiagnosticSomeString _) diag]
    [CompilerDiagnosticNoString
      (cdiag.compiler-diagnostic-tool (TestHarness) diag)]))

(define (tltest-report-child-status-with-newline
  [status : i64]
  [ends-with-newline? : bool])
  (:cold) : unit
  (if ends-with-newline?
    unit
    (io.print-error "\n"))
  (io.print-error
    (cdiag.compiler-diagnostic-tool-message
      (TestHarness)
      (str_cat.str-cat
        "typelisp test: test executable exited with exit status: "
        (string.int->string status)
        "\n"))))

(define (tltest-report-child-status [status : i64] [stderr : String])
  (:cold) : unit
  (tltest-report-child-status-with-newline
    status
    (tltest-stderr-ends-with-newline? stderr)))

(define (tltest-diagnostic-with-source-fallback
  [source : String]
  [diag : cdiag.CompilerDiagnostic])
  (:cold) : cdiag.CompilerDiagnostic
  (cdiag.compiler-diagnostic-with-fallback-path diag source))

;; Snapshot loaded physical provenance before checking or lowering consumes
;; the declarations and before inline harness collection rebuilds their paths.
(defstruct TlTestDiagnosticSource
  (physical-path String)
  (paths sym_i64_env.SymI64Env))

(define (tltest-diagnostic-source
  [source : String]
  [decls : (& decls ast.AstDeclList)]
  [paths : (& paths ast.AstDeclPathList)])
  (:cold) : TlTestDiagnosticSource
  (let
    [physical-paths : sym_i64_env.SymI64Env (sym_i64_env.sym-i64-empty)]
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (let
        [provenance : i64 (ast.ast-decl-path-list-provenance-id paths index -1)]
        (when
          (and
            (>= provenance 0)
            (match (ast.ast-decl-list-ref-borrowed decls index)
              [(Module _) false]
              [_ true]))
          (let
            [path : i64 (ci.intern (ast.ast-decl-path-list-get paths index ""))]
            [previous : i64
              (sym_i64_env.sym-i64-lookup-id-or (& physical-paths) path -1)]
            (when
              (and (not (= previous provenance)) (not (= previous -2)))
              (set!
                physical-paths
                (sym_i64_env.sym-i64-bind-id
                  physical-paths
                  path
                  (if (= previous -1)
                    provenance
                    -2))))))))
    (TlTestDiagnosticSource source physical-paths)))

(define (tltest-render-source-diagnostic
  [source : String]
  [diagnostic-source : TlTestDiagnosticSource]
  [diag : cdiag.CompilerDiagnostic])
  (:cold) : String
  (let
    [located : cdiag.CompilerDiagnostic
      (tltest-diagnostic-with-source-fallback (string.copy (& source)) diag)]
    [sources : cdiag.CompilerDiagnosticSources
      (driver.compiler-driver-diagnostic-sources-new)]
    [provenance : sym_i64_env.SymI64Env
      (sym_i64_env.sym-i64-bind-id
        diagnostic-source.paths
        (ci.intern source)
        (ci.intern diagnostic-source.physical-path))]
    (driver.compiler-driver-render-source-diagnostic-resolving
      (&mut sources)
      located
      (& provenance))))

(define (tltest-executable-spawn-detail [bin-path : String])
  (:cold) : String
  (match (build_run_core.source-tool-try-file-exists? bin-path)
    [(OkIoBool exists)
      (if exists
        "test executable exists; child-process spawn failed"
        "test executable is missing after link")]
    [(ErrIoBool error)
      (str_cat.str-cat
        "could not inspect test executable: "
        (io.error-message error))]))

(define (tltest-run-executable-error-message
  [bin-path : String]
  [temp-dir : String]
  [error : process.ProcessError])
  (:cold) : String
  (str_cat.str-cat
    "Error: failed to run test executable '"
    (string.copy (& bin-path))
    "': "
    (process.error-message error)
    " ("
    (tltest-executable-spawn-detail bin-path)
    "); preserving test artifacts in '"
    temp-dir
    "'\n"))

(define (tltest-stdlib-env-fixture-source? [source : (& str)])
  (:cold) : bool
  (let
    [normalized : String (compiler_load.compiler-load-normalize-path source)]
    (or
      (string.eq normalized "stdlib/env.tl")
      (string.eq normalized "stdlib/tests/env_api.tl"))))

(define (tltest-stdlib-env-fixture-path
  [target : be_state.CompilerBackendTarget])
  (:cold) : String
  (if (be_facts.compiler-backend-target-windows? target)
    "one;two;three"
    "one:two:three"))

(define (tltest-stdlib-env-fixture-env
  [target : be_state.CompilerBackendTarget])
  (:cold) : process.ProcessEnvList
  (process.env-cons
    "TYPELISP_STDLIB_TEST_EMPTY"
    ""
    (process.env-cons
      "TYPELISP_STDLIB_TEST_VALUE"
      "env-value-854"
      (process.env-cons
        "TYPELISP_STDLIB_TEST_PATH"
        (tltest-stdlib-env-fixture-path target)
        (process.env-empty)))))

;; Test harnesses use the driver's target/backend mode pairing, just like
;; compile/build/run. A target-neutral Scalar lower mode misses target ABI
;; rules, including Win64's caller copy for by-value aggregates (#8009).
(defenum TlTestChildOutcome
  (:must-use)
  (Exited process.ProcessCapturedOutput harness.Completion)
  (TimedOut process.ProcessCapturedOutput harness.Completion)
  (OutputLimited process.ProcessCapturedOutput harness.Completion)
  (InfrastructureFailed String))

(define (tltest-capture-failure [failure : process.ProcessCaptureFailure])
  (:cold) : String
  (match failure
    [(ProcessCaptureProcessFailed error) (process.error-message error)]
    [(ProcessCaptureObservationFailed _ code)
      (str_cat.str-cat
        "capture size query failed ("
        (string.int->string code)
        ")")]
    [(ProcessCaptureReadbackFailed _ _) "capture readback failed"]))

;; A timeout transfers the live authority once. Settle the owned tree and
;; release its section before returning to the coordinator.
(define (tltest-await-harness
  [child : (&mut process.ProcessChild)]
  [channel : (& harness.ParentChannel)]
  [milliseconds : i64])
  (:cold) : TlTestChildOutcome
  (match (process.wait-for-capture child milliseconds)
    [(ProcessCaptureReady output)
      (let
        [completion : harness.Completion
          (harness.parent-completion channel output.status)]
        (Exited output completion))]
    [(ProcessCaptureOutputLimit output)
      (let
        [completion : harness.Completion
          (harness.parent-completion channel output.status)]
        (OutputLimited output completion))]
    [(ProcessCaptureTimeout running)
      (with
        ([pending running process.cleanup-process-child])
        (match (process.terminate-and-wait-capture (&mut pending))
          [(ProcessCaptureReady output)
            (let
              [completion : harness.Completion
                (harness.parent-completion channel output.status)]
              (TimedOut output completion))]
          [(ProcessCaptureOutputLimit output)
            (let
              [completion : harness.Completion
                (harness.parent-completion channel output.status)]
              (OutputLimited output completion))]
          [(ProcessCaptureWaitErr failure)
            (InfrastructureFailed (tltest-capture-failure failure))]
          [(ProcessCaptureTimeout live)
            (with
              ([_child live process.cleanup-process-child])
              (InfrastructureFailed
                "process: termination did not settle the test child"))]))]
    [(ProcessCaptureWaitErr failure)
      (process.cleanup-process-capture-wait-result
        (process.terminate-and-wait-capture child))
      (InfrastructureFailed (tltest-capture-failure failure))]))

(define (tltest-run-harness-child
  [command : process.ProcessCommand]
  [file : i64]
  [ordinal : i64]
  [legacy-count : i64]
  [fail-fast : bool]
  [milliseconds : i64])
  (:cold) : TlTestChildOutcome
  (let
    [start : i64 (time.ms-or (time.monotonic-ms) -1)]
    (when
      (< start 0)
      (return (InfrastructureFailed "monotonic clock unavailable")))
    (match (process.capture-limits
      tltest-stream-limit
      tltest-stream-limit
      (process.FailAndTerminate))
      [(ErrProcessCaptureLimits error)
        (InfrastructureFailed (process.error-message error))]
      [(OkProcessCaptureLimits limits)
        (with
          ([channel
              (harness.open-parent-channel file ordinal legacy-count fail-fast)
              harness.cleanup-parent-channel])
          (match (unsafe
            (process.start-test-harness command (&mut channel) (& limits)))
            [(ErrProcessChild error)
              (InfrastructureFailed (process.error-message error))]
            [(OkProcessChild started)
              (with
                ([child started process.cleanup-process-child])
                (let
                  [remaining : i64 (tltest-time-remaining start milliseconds)]
                  (if (< remaining 0)
                    (begin
                      (process.cleanup-process-capture-wait-result
                        (process.terminate-and-wait-capture (&mut child)))
                      (InfrastructureFailed "monotonic clock unavailable"))
                    (tltest-await-harness (&mut child) (& channel) remaining))))]))])))

(define (tltest-run-command
  [files : (& build_run_core.SourceToolTempFiles)]
  [target : be_state.CompilerBackendTarget]
  [source : (& str)])
  (:cold) : process.ProcessCommand
  (build_run_core.source-tool-command-for-target
    target
    (process.command-with-env-list
      (process.command (string.copy (& files.bin)) (process.args-empty))
      (if (tltest-stdlib-env-fixture-source? source)
        (tltest-stdlib-env-fixture-env target)
        (process.env-empty)))))

(define (tltest-time-remaining [start : i64] [budget : i64])
  (:cold) : i64
  (let
    [now : i64 (time.ms-or (time.monotonic-ms) -1)]
    (if (< now start)
      -1
      (let
        [elapsed : i64 (- now start)]
        (if (>= elapsed budget)
          0
          (- budget elapsed))))))

(define (tltest-suite-remaining [settings : (& TestExecutionSettings)])
  (:cold) : i64
  (if (= settings.suite-timeout-ms 0)
    0x7fffffffffffffff
    (tltest-time-remaining settings.suite-start-ms settings.suite-timeout-ms)))

(define (tltest-case-milliseconds
  [settings : (& TestExecutionSettings)]
  [override : i64]
  [suite-remaining : i64])
  (:cold) : i64
  (let
    [limit : i64
      (cond
        [(> override 0) override]
        [(> settings.timeout-ms 0) settings.timeout-ms]
        [else 60000])]
    (if (< limit suite-remaining)
      limit
      suite-remaining)))

(define (tltest-show-case-output?
  [settings : (& TestExecutionSettings)]
  [failure? : bool])
  (:cold) : bool
  (match (& settings.output-policy)
    [(Failures) failure?]
    [(All) true]
    [(None) false]))

(define (tltest-forward-case-streams
  [output : (& process.ProcessCapturedOutput)]
  [write-status : (&mut i64)])
  (:cold) : unit
  (cond
    [(events.machine?)
      (io.stderr-write (byte_buf.as-bytes (& output.stdout.bytes)))]
    [(= (deref write-status) 0)
      (set!
        (deref write-status)
        (events.write-bytes-guarded
          1
          (byte_buf.as-bytes (& output.stdout.bytes))))]
    [else unit])
  (io.stderr-write (byte_buf.as-bytes (& output.stderr.bytes))))

(define (tltest-write-staged-report [text : String] [write-status : (&mut i64)]) : unit
  (if (events.machine?)
    (events.write-progress (& text))
    (when
      (= (deref write-status) 0)
      (set! (deref write-status) (events.write-guarded 1 (& text))))))

(define (tltest-output-limit-message
  [output : (& process.ProcessCapturedOutput)])
  (:cold) : String
  (str_cat.str-cat
    "output limit exceeded (stdout "
    (string.int->string output.stdout.observed)
    " bytes, stderr "
    (string.int->string output.stderr.observed)
    " bytes)"))

;; Owned case results. Every selected case yields one report: the human
;; renderer, the NDJSON events and the JUnit sink all read that report, so no
;; sink re-derives state from rendered text.
(defenum TlTestStatus
  (Pass)
  (Fail)
  (ShouldFail)
  (Ignored)
  (SlowSkipped)
  (Crash)
  (Timeout)
  (SpawnError)
  (NotRun))

(define (tltest-status-name [status : (& TlTestStatus)]) : String
  (match status
    [(Pass) "pass"]
    [(Fail) "fail"]
    [(ShouldFail) "should-fail"]
    [(Ignored) "ignored"]
    [(SlowSkipped) "slow-skipped"]
    [(Crash) "crash"]
    [(Timeout) "timeout"]
    [(SpawnError) "spawn-error"]
    [(NotRun) "not-run"]))

;; Statuses that fail the run and count toward --fail-fast.
(define (tltest-status-failed? [status : (& TlTestStatus)]) : bool
  (match status
    [(or (Fail) (Crash) (Timeout) (SpawnError)) true]
    [_ false]))

(defenum TlTestCaseOutput
  (NoOutput)
  (Captured process.ProcessCapturedOutput))

(defstruct TlTestCaseReport
  (name String)
  (path String)
  ;; Zero when the case has no declaration line (integration programs).
  (line i64)
  (status TlTestStatus)
  ;; The text after a FAILED line, a skip reason, or the not-run cause.
  (reason String)
  ;; Assertion diagnostics the harness reported for this case.
  (detail String)
  (assertion bool)
  ;; -1 when no child exit status was observed for this case.
  (exit-code i64)
  ;; -1 when the case had no process of its own.
  (duration-ms i64)
  (output TlTestCaseOutput))

(define (tltest-case-report
  [test : (& InlineTest)]
  [status : TlTestStatus]
  [reason : String]) : TlTestCaseReport
  (match test
    [(Case name path _ _ line _ _ _ _ _ _ _)
      (TlTestCaseReport
        (string.copy name)
        (string.copy path)
        line
        status
        reason
        ""
        false
        -1
        -1
        (NoOutput))]))

(define (tltest-integration-case-report
  [source : (& str)]
  [status : TlTestStatus]
  [reason : String]) : TlTestCaseReport
  (TlTestCaseReport
    (string.copy source)
    (string.copy source)
    0
    status
    reason
    ""
    false
    -1
    -1
    (NoOutput)))

;; Ignored and slow cases are reported without running.
(define (tltest-skip-case-report [test : (& InlineTest)]) : TlTestCaseReport
  (match test
    [(Case _ _ _ _ _ _ _ _ _ selection _ _)
      (match selection
        [(Ignored reason)
          (tltest-case-report test (Ignored) (string.copy reason))]
        [_ (tltest-case-report test (SlowSkipped) "slow")])]))

(define (tltest-case-expects-failure? [test : (& InlineTest)])
  (:cold) : bool
  (match test
    [(Case _ _ _ _ _ _ _ _ _ _ _ expected) (not (string.eq expected ""))]))

;; Classify one harness-reported completion. The legacy in-process suite and
;; the isolated child share this rule.
(define (tltest-completed-case-report
  [test : (& InlineTest)]
  [status : i64]
  [message : (& str)]
  [exceeded? : bool])
  (:cold) : TlTestCaseReport
  (let
    [expected? : bool (tltest-case-expects-failure? test)]
    [report : TlTestCaseReport
      (cond
        [exceeded?
          (tltest-case-report
            test
            (Fail)
            "assertion diagnostic output limit exceeded")]
        [(!= (= status 1) expected?)
          (tltest-case-report
            test
            (Fail)
            (if expected?
              "unexpected pass"
              ""))]
        [expected? (tltest-case-report test (ShouldFail) "")]
        [else (tltest-case-report test (Pass) "")])]
    (unless
      exceeded?
      (set! report.detail (string.copy message))
      (set! report.assertion true))
    report))

(define (tltest-elapsed-ms [start : i64] [end : i64]) : i64
  (if (and (>= start 0) (>= end start))
    (- end start)
    -1))

(defstruct TlTestStatusCounts
  (pass i64)
  (fail i64)
  (should-fail i64)
  (ignored i64)
  (slow-skipped i64)
  (crash i64)
  (timeout i64)
  (spawn-error i64)
  (not-run i64)
  (duration-ms i64))

(define (tltest-status-counts-new) : TlTestStatusCounts
  (TlTestStatusCounts 0 0 0 0 0 0 0 0 0 0))

(define (tltest-status-counts-total [counts : (& TlTestStatusCounts)]) : i64
  (+
    counts.pass
    counts.fail
    counts.should-fail
    counts.ignored
    counts.slow-skipped
    counts.crash
    counts.timeout
    counts.spawn-error
    counts.not-run))

(define (tltest-status-counts-add!
  [counts : (&mut TlTestStatusCounts)]
  [report : (& TlTestCaseReport)]) : unit
  (match report.status
    [(Pass) (+= counts.pass 1)]
    [(Fail) (+= counts.fail 1)]
    [(ShouldFail) (+= counts.should-fail 1)]
    [(Ignored) (+= counts.ignored 1)]
    [(SlowSkipped) (+= counts.slow-skipped 1)]
    [(Crash) (+= counts.crash 1)]
    [(Timeout) (+= counts.timeout 1)]
    [(SpawnError) (+= counts.spawn-error 1)]
    [(NotRun) (+= counts.not-run 1)])
  (when (> report.duration-ms 0) (+= counts.duration-ms report.duration-ms)))

;; XML 1.0 Char production.
(define (tltest-xml-char? [code : i64]) : bool
  (or
    (= code 9)
    (= code 10)
    (= code 13)
    (and (>= code 0x20) (<= code 0xd7ff))
    (and (>= code 0xe000) (<= code 0xfffd))
    (and (>= code 0x10000) (<= code 0x10ffff))))

;; True when every byte belongs to a valid UTF-8 scalar that XML 1.0 can
;; carry, so escaped text round-trips through a conforming parser.
(define (tltest-xml-text? [text : (& str)]) : bool
  (let
    [length : i64 (string.string-length text)]
    [index : i64 0]
    (while (< index length)
      (match (utf8.decode-prefix-at text index length)
        [(Scalar scalar next)
          (unless (tltest-xml-char? (cast scalar.value : i64)) (return false))
          (set! index next)]
        [(Error _) (return false)]
        [(End) (set! index length)]))
    true))

;; Escape markup and the characters a parser would normalize. CR is always a
;; reference; attributes also keep TAB and LF as references. A scalar XML
;; cannot carry, or an invalid byte, becomes U+FFFD; payload callers check
;; `tltest-xml-text?` first and fall back to base64 instead.
(define (tltest-xml-append
  [out : (&mut buf.ByteBufBuilder)]
  [text : (& str)]
  [attribute? : bool]) : unit
  (let
    [length : i64 (string.string-length text)]
    [start : i64 0]
    [index : i64 0]
    (while (< index length)
      (let
        [next : i64 (+ index 1)]
        [replacement : String ""]
        (match (utf8.decode-prefix-at text index length)
          [(Scalar scalar after)
            (let
              [code : i64 (cast scalar.value : i64)]
              (set! next after)
              (cond
                [(= code 38) (set! replacement "&amp;")]
                [(= code 60) (set! replacement "&lt;")]
                [(= code 62) (set! replacement "&gt;")]
                [(= code 34) (set! replacement "&quot;")]
                [(= code 13) (set! replacement "&#13;")]
                [(and attribute? (= code 10)) (set! replacement "&#10;")]
                [(and attribute? (= code 9)) (set! replacement "&#9;")]
                [(not (tltest-xml-char? code)) (set! replacement "�")]
                [else unit]))]
          [(Error _) (set! replacement "�")]
          [(End) (set! next length)])
        (when
          (> (string.string-length (& replacement)) 0)
          (buf.byte-buf-builder-append-string
            out
            (string.substring text start (- index start)))
          (buf.byte-buf-builder-append-string out replacement)
          (set! start next))
        (set! index next)))
    (buf.byte-buf-builder-append-string
      out
      (string.substring text start (- length start)))))

(define (tltest-xml-attribute
  [out : (&mut buf.ByteBufBuilder)]
  [name : (& str)]
  [value : (& str)]) : unit
  (buf.byte-buf-builder-append-string out " ")
  (buf.byte-buf-builder-append-string out (string.copy name))
  (buf.byte-buf-builder-append-string out "=\"")
  (tltest-xml-append out value true)
  (buf.byte-buf-builder-append-string out "\""))

(define (tltest-xml-property
  [out : (&mut buf.ByteBufBuilder)]
  [indent : (& str)]
  [name : (& str)]
  [value : (& str)]) : unit
  (buf.byte-buf-builder-append-string out (string.copy indent))
  (buf.byte-buf-builder-append-string out "<property")
  (tltest-xml-attribute out "name" name)
  (tltest-xml-attribute out "value" value)
  (buf.byte-buf-builder-append-string out "/>\n"))

;; Locale-independent seconds with millisecond precision.
(define (tltest-junit-seconds [milliseconds : i64]) : String
  (let
    [ms : i64
      (if (< milliseconds 0)
        0
        milliseconds)]
    [fraction : i64 (% ms 1000)]
    (str_cat.str-cat
      (string.int->string (/ ms 1000))
      (cond [(< fraction 10) ".00"] [(< fraction 100) ".0"] [else "."])
      (string.int->string fraction))))

;; A payload is XML text when it can round-trip, and base64 otherwise.
(define (tltest-xml-payload [out : (&mut buf.ByteBufBuilder)] [text : (& str)]) : unit
  (if (tltest-xml-text? text)
    (tltest-xml-append out text false)
    (buf.byte-buf-builder-append-string
      out
      (events.base64-text (byte_buf.str-as-bytes text)))))

(define (tltest-report-stream-text
  [report : (& TlTestCaseReport)]
  [stdout? : bool]) : String
  (match (& report.output)
    [(Captured output)
      (byte_buf.bytes-to-string
        (byte_buf.as-bytes
          (if stdout?
            (& output.stdout.bytes)
            (& output.stderr.bytes))))]
    [(NoOutput) ""]))

(define (tltest-junit-stream
  [out : (&mut buf.ByteBufBuilder)]
  [element : (& str)]
  [text : (& str)]) : unit
  (unless
    (= (string.string-length text) 0)
    (buf.byte-buf-builder-append-string out "      <")
    (buf.byte-buf-builder-append-string out (string.copy element))
    (buf.byte-buf-builder-append-string out ">")
    (tltest-xml-payload out text)
    (buf.byte-buf-builder-append-string out "</")
    (buf.byte-buf-builder-append-string out (string.copy element))
    (buf.byte-buf-builder-append-string out ">\n")))

(define (tltest-junit-outcome-message [report : (& TlTestCaseReport)]) : String
  (if (= (string.string-length (& report.reason)) 0)
    (match report.status
      [(Fail) "assertion failed"]
      [_ (tltest-status-name (& report.status))])
    (string.copy (& report.reason))))

;; One `<testcase>`. Payload elements whose bytes are not XML text carry
;; base64 and a `typelisp.<element>.encoding` property set to "base64".
(define (tltest-junit-case-xml
  [ordinal : i64]
  [suite : (& str)]
  [report : (& TlTestCaseReport)]
  [output? : bool]) : String
  (let
    [out : buf.ByteBufBuilder (buf.byte-buf-builder-with-capacity 512)]
    [stdout : String
      (if output?
        (tltest-report-stream-text report true)
        "")]
    [stderr : String
      (if output?
        (tltest-report-stream-text report false)
        "")]
    [outcome : String
      (match report.status
        [(Fail) "failure"]
        [(or (Crash) (Timeout) (SpawnError)) "error"]
        [(or (Ignored) (SlowSkipped) (NotRun)) "skipped"]
        [_ ""])]
    [detail? : bool
      (and
        (string.eq (& outcome) "failure")
        (> (string.string-length (& report.detail)) 0))]
    (buf.byte-buf-builder-append-string (&mut out) "    <testcase")
    (tltest-xml-attribute (&mut out) "classname" suite)
    (tltest-xml-attribute (&mut out) "name" (& report.name))
    (unless
      (string.eq (& report.path) "")
      (tltest-xml-attribute (&mut out) "file" (& report.path)))
    (when
      (> report.line 0)
      (tltest-xml-attribute
        (&mut out)
        "line"
        (& (string.int->string report.line))))
    (tltest-xml-attribute
      (&mut out)
      "time"
      (& (tltest-junit-seconds report.duration-ms)))
    (buf.byte-buf-builder-append-string (&mut out) ">\n      <properties>\n")
    (tltest-xml-property
      (&mut out)
      "        "
      "typelisp.ordinal"
      (& (string.int->string ordinal)))
    (tltest-xml-property
      (&mut out)
      "        "
      "typelisp.status"
      (& (tltest-status-name (& report.status))))
    (when
      (>= report.exit-code 0)
      (tltest-xml-property
        (&mut out)
        "        "
        "typelisp.exit-code"
        (& (string.int->string report.exit-code))))
    (when
      (and detail? (not (tltest-xml-text? (& report.detail))))
      (tltest-xml-property
        (&mut out)
        "        "
        "typelisp.failure.encoding"
        "base64"))
    (unless
      (tltest-xml-text? (& stdout))
      (tltest-xml-property
        (&mut out)
        "        "
        "typelisp.system-out.encoding"
        "base64"))
    (unless
      (tltest-xml-text? (& stderr))
      (tltest-xml-property
        (&mut out)
        "        "
        "typelisp.system-err.encoding"
        "base64"))
    (buf.byte-buf-builder-append-string (&mut out) "      </properties>\n")
    (unless
      (string.eq (& outcome) "")
      (buf.byte-buf-builder-append-string (&mut out) "      <")
      (buf.byte-buf-builder-append-string (&mut out) (string.copy (& outcome)))
      (unless
        (string.eq (& outcome) "skipped")
        (tltest-xml-attribute
          (&mut out)
          "type"
          (& (tltest-status-name (& report.status)))))
      (tltest-xml-attribute
        (&mut out)
        "message"
        (& (tltest-junit-outcome-message report)))
      (if detail?
        (begin
          (buf.byte-buf-builder-append-string (&mut out) ">")
          (tltest-xml-payload (&mut out) (& report.detail))
          (buf.byte-buf-builder-append-string (&mut out) "</")
          (buf.byte-buf-builder-append-string
            (&mut out)
            (string.copy (& outcome)))
          (buf.byte-buf-builder-append-string (&mut out) ">\n"))
        (buf.byte-buf-builder-append-string (&mut out) "/>\n")))
    (tltest-junit-stream (&mut out) "system-out" (& stdout))
    (tltest-junit-stream (&mut out) "system-err" (& stderr))
    (buf.byte-buf-builder-append-string (&mut out) "    </testcase>\n")
    (buf.byte-buf-builder-finish-string (& out))))

(define (tltest-junit-count-attributes
  [out : (&mut buf.ByteBufBuilder)]
  [counts : (& TlTestStatusCounts)]) : unit
  (tltest-xml-attribute
    out
    "tests"
    (& (string.int->string (tltest-status-counts-total counts))))
  (tltest-xml-attribute out "failures" (& (string.int->string counts.fail)))
  (tltest-xml-attribute
    out
    "errors"
    (& (string.int->string (+ counts.crash counts.timeout counts.spawn-error))))
  (tltest-xml-attribute
    out
    "skipped"
    (&
      (string.int->string (+ counts.ignored counts.slow-skipped counts.not-run))))
  (tltest-xml-attribute
    out
    "time"
    (& (tltest-junit-seconds counts.duration-ms))))

;; The `<testsuite>` start tag and properties of one source.
(define (tltest-junit-suite-open
  [suite : (& str)]
  [counts : (& TlTestStatusCounts)]
  [seed : (& str)]) : String
  (let
    [out : buf.ByteBufBuilder (buf.byte-buf-builder-with-capacity 256)]
    (buf.byte-buf-builder-append-string (&mut out) "  <testsuite")
    (tltest-xml-attribute (&mut out) "name" suite)
    (tltest-junit-count-attributes (&mut out) counts)
    (buf.byte-buf-builder-append-string (&mut out) ">\n")
    (unless
      (string.eq seed "")
      (buf.byte-buf-builder-append-string (&mut out) "    <properties>\n")
      (tltest-xml-property (&mut out) "      " "typelisp.seed" seed)
      (buf.byte-buf-builder-append-string (&mut out) "    </properties>\n"))
    (buf.byte-buf-builder-finish-string (& out))))

(define tltest-junit-suite-close : String
  "  </testsuite>\n")

;; The XML declaration and the `<testsuites>` start tag with command totals.
(define (tltest-junit-document-open [counts : (& TlTestStatusCounts)]) : String
  (let
    [out : buf.ByteBufBuilder (buf.byte-buf-builder-with-capacity 256)]
    (buf.byte-buf-builder-append-string
      (&mut out)
      "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<testsuites name=\"typelisp\"")
    (tltest-junit-count-attributes (&mut out) counts)
    (buf.byte-buf-builder-append-string (&mut out) ">\n")
    (buf.byte-buf-builder-finish-string (& out))))

(define tltest-junit-document-close : String
  "</testsuites>\n")

;; One whole suite or document as a string, for small reports and tests.
(define (tltest-junit-suite-xml
  [suite : (& str)]
  [counts : (& TlTestStatusCounts)]
  [seed : (& str)]
  [cases : (& str)]) : String
  (str_cat.str-cat
    (tltest-junit-suite-open suite counts seed)
    (string.copy cases)
    (string.copy (& tltest-junit-suite-close))))

(define (tltest-junit-document
  [counts : (& TlTestStatusCounts)]
  [suites : (& str)]) : String
  (str_cat.str-cat
    (tltest-junit-document-open counts)
    (string.copy suites)
    (string.copy (& tltest-junit-document-close))))

;; Command-wide report state. Results reach it in selection-ordinal order
;; whatever order children finish in. Rendered JUnit suites live in a
;; reporter-owned arena because case arenas are rewound or destroyed after
;; each result.
(defstruct TlTestReporter
  (events bool)
  (junit-path String)
  ;; JUnit keeps captured streams only for cases this policy shows, so
  ;; passing cases' output is never retained.
  (output-policy TestOutputPolicy)
  (owner i64)
  (suites buf.ByteBufBuilder)
  (cases buf.ByteBufBuilder)
  (suite String)
  (suite-open bool)
  (suite-reported i64)
  (suite-counts TlTestStatusCounts)
  (counts TlTestStatusCounts)
  (discovered i64)
  (next i64)
  (started bool)
  (seed String))

(define tltest-reporter : TlTestReporter
  (TlTestReporter
    false
    ""
    (Failures)
    0
    (buf.byte-buf-builder-new)
    (buf.byte-buf-builder-new)
    ""
    false
    0
    (tltest-status-counts-new)
    (tltest-status-counts-new)
    0
    0
    false
    ""))

(define (tltest-reporter-active?) : bool
  (> tltest-reporter.owner 0))

(define (tltest-reporter-junit?) : bool
  (> (string.string-length (& tltest-reporter.junit-path)) 0))

(define (tltest-reporter-arena) : arena.Arena
  (unsafe
    (arena.from-raw-handle tltest-reporter.owner)))

(define (tltest-reporter-open! [settings : (& settings TestExecutionSettings)]) : unit
  (when
    (or (events.enabled?) (> (string.string-length (& settings.junit)) 0))
    (let
      [handle : i64 (arena.raw-handle (arena.make))]
      [junit-path : (& settings str) (& settings.junit)]
      (set! tltest-reporter.owner handle)
      (set! tltest-reporter.events (events.enabled?))
      (set!
        tltest-reporter.output-policy
        (match (& settings.output-policy)
          [(Failures) (Failures)]
          [(All) (All)]
          [(None) (None)]))
      (in-arena
        (tltest-reporter-arena)
        (set! tltest-reporter.junit-path (string.copy junit-path))
        (set! tltest-reporter.suites (buf.byte-buf-builder-with-capacity 4096))
        (set! tltest-reporter.cases (buf.byte-buf-builder-with-capacity 4096))))))

(define (tltest-reporter-set-seed! [seed : (& str)]) : unit
  (when
    (tltest-reporter-active?)
    (in-arena
      (tltest-reporter-arena)
      (set! tltest-reporter.seed (string.copy seed)))))

(define (tltest-event-identity
  [out : (&mut events.EventRecord)]
  [ordinal : i64]
  [suite : (& str)]
  [name : (& str)]
  [path : (& str)]
  [line : i64]) : unit
  (events.int-field out "ordinal" ordinal)
  (events.string-field out "suite" suite)
  (events.string-field out "name" name)
  (events.string-field out "path" path)
  (events.field out "line")
  (events.append
    out
    (if (> line 0)
      (string.int->string line)
      "null")))

(define (tltest-event-nullable-int
  [out : (&mut events.EventRecord)]
  [key : (& str)]
  [value : i64]) : unit
  (events.field out key)
  (events.append
    out
    (if (>= value 0)
      (string.int->string value)
      "null")))

(define (tltest-discovery-event!
  [suite : (& str)]
  [name : (& str)]
  [path : (& str)]
  [line : i64]
  [kind : (& str)]
  [selection : (& str)]
  [skip-reason : (& str)]
  [should-fail : (& str)]
  [timeout-ms : i64]) : unit
  (with-scratch
    (let
      [out : events.EventRecord (events.begin-record "test-discovery")]
      (tltest-event-identity
        (&mut out)
        tltest-reporter.discovered
        suite
        name
        path
        line)
      (events.string-field (&mut out) "test_kind" kind)
      (events.string-field (&mut out) "selection" selection)
      (events.nullable-string-field (&mut out) "skip_reason" skip-reason)
      (events.nullable-string-field (&mut out) "should_fail" should-fail)
      (tltest-event-nullable-int
        (&mut out)
        "timeout_ms"
        (if (> timeout-ms 0)
          timeout-ms
          -1))
      (events.finish-record! out))))

;; Discovery records precede every start and result, in selection order.
(define (tltest-report-discover!
  [suite : (& str)]
  [tests : (& (__tl_dyn-array InlineTest))]
  [integration? : bool]) : unit
  (when
    (tltest-reporter-active?)
    (set! tltest-reporter.started true)
    (if integration?
      (begin
        (when
          tltest-reporter.events
          (tltest-discovery-event!
            suite
            suite
            suite
            0
            "integration"
            "run"
            ""
            ""
            0))
        (+= tltest-reporter.discovered 1))
      (for [index (iterator.range 0 (array-length tests))]
        (match (& (array-ref tests index))
          [(Case name path _ _ line _ _ _ _ selection timeout expected)
            (when
              tltest-reporter.events
              (let
                [selection-name : String
                  (match selection
                    [(Run) "run"]
                    [(Ignored _) "ignored"]
                    [(SlowSkipped) "slow-skipped"])]
                [skip-reason : String
                  (match selection
                    [(Ignored reason) (string.copy reason)]
                    [_ ""])]
                (tltest-discovery-event!
                  suite
                  name
                  path
                  line
                  "inline"
                  (& selection-name)
                  (& skip-reason)
                  expected
                  timeout)))])
        (+= tltest-reporter.discovered 1)))))

(define (tltest-report-suite-begin! [suite : (& str)]) : unit
  (when
    (tltest-reporter-active?)
    (in-arena
      (tltest-reporter-arena)
      (set! tltest-reporter.suite (string.copy suite)))
    (set! tltest-reporter.suite-open true)
    (set! tltest-reporter.suite-reported 0)
    (set! tltest-reporter.suite-counts (tltest-status-counts-new))
    (set! tltest-reporter.cases.len 0)))

(define (tltest-result-event! [ordinal : i64] [report : (& TlTestCaseReport)]) : unit
  (with-scratch
    (let
      [out : events.EventRecord (events.begin-record "test-result")]
      (tltest-event-identity
        (&mut out)
        ordinal
        (& tltest-reporter.suite)
        (& report.name)
        (& report.path)
        report.line)
      (events.string-field
        (&mut out)
        "status"
        (& (tltest-status-name (& report.status))))
      (tltest-event-nullable-int (&mut out) "duration_ms" report.duration-ms)
      (events.nullable-string-field (&mut out) "message" (& report.reason))
      (events.nullable-string-field (&mut out) "details" (& report.detail))
      (tltest-event-nullable-int (&mut out) "exit_code" report.exit-code)
      (let
        [stdout : String (tltest-report-stream-text report true)]
        [stderr : String (tltest-report-stream-text report false)]
        (events.bytes-field (&mut out) "stdout" "stdout_encoding" (& stdout))
        (events.bytes-field (&mut out) "stderr" "stderr_encoding" (& stderr)))
      (events.finish-record! out))))

;; Hand one finished case to the event and JUnit sinks.
(define (tltest-report-case! [report : (& TlTestCaseReport)]) : unit
  (when
    (and (tltest-reporter-active?) tltest-reporter.suite-open)
    (let
      [ordinal : i64 tltest-reporter.next]
      (when
        tltest-reporter.events
        (match report.status
          [(or (Ignored) (SlowSkipped) (NotRun)) unit]
          [_
            (with-scratch
              (let
                [out : events.EventRecord (events.begin-record "test-start")]
                (tltest-event-identity
                  (&mut out)
                  ordinal
                  (& tltest-reporter.suite)
                  (& report.name)
                  (& report.path)
                  report.line)
                (events.finish-record! out)))])
        (tltest-result-event! ordinal report))
      (when
        (tltest-reporter-junit?)
        (let
          [text : String
            (tltest-junit-case-xml
              ordinal
              (& tltest-reporter.suite)
              report
              (match (& tltest-reporter.output-policy)
                [(Failures) (tltest-status-failed? (& report.status))]
                [(All) true]
                [(None) false]))]
          (in-arena
            (tltest-reporter-arena)
            (buf.byte-buf-builder-append-string
              (&mut tltest-reporter.cases)
              text))))
      (tltest-status-counts-add! (&mut tltest-reporter.suite-counts) report)
      (tltest-status-counts-add! (&mut tltest-reporter.counts) report)
      (+= tltest-reporter.next 1)
      (+= tltest-reporter.suite-reported 1))))

(define (tltest-summary-event!
  [suite : (& str)]
  [counts : (& TlTestStatusCounts)]) : unit
  (with-scratch
    (let
      [out : events.EventRecord (events.begin-record "test-summary")]
      (events.nullable-string-field (&mut out) "suite" suite)
      (events.int-field (&mut out) "pass" counts.pass)
      (events.int-field (&mut out) "fail" counts.fail)
      (events.int-field (&mut out) "should_fail" counts.should-fail)
      (events.int-field (&mut out) "ignored" counts.ignored)
      (events.int-field (&mut out) "slow_skipped" counts.slow-skipped)
      (events.int-field (&mut out) "crash" counts.crash)
      (events.int-field (&mut out) "timeout" counts.timeout)
      (events.int-field (&mut out) "spawn_error" counts.spawn-error)
      (events.int-field (&mut out) "not_run" counts.not-run)
      (events.int-field (&mut out) "total" (tltest-status-counts-total counts))
      (events.int-field (&mut out) "duration_ms" counts.duration-ms)
      (events.nullable-string-field (&mut out) "seed" (& tltest-reporter.seed))
      (events.finish-record! out))))

;; Close one source. Cases a path never reported (an early return) become
;; not-run so every discovered case has exactly one result.
;; A case the run never reached: selected cases are not-run with `reason`,
;; ignored and slow cases keep their skip status.
(define (tltest-unreached-case-report
  [test : (& InlineTest)]
  [reason : (& str)]) : TlTestCaseReport
  (match test
    [(Case _ _ _ _ _ _ _ _ _ (Run) _ _)
      (tltest-case-report test (NotRun) (string.copy reason))]
    [_ (tltest-skip-case-report test)]))

;; `reason` is the cause recorded for selected cases that never ran.
(define (tltest-report-suite-end!
  [tests : (& (__tl_dyn-array InlineTest))]
  [integration? : bool]
  [reason : (& str)]) : unit
  (when
    (and (tltest-reporter-active?) tltest-reporter.suite-open)
    (let
      [expected : i64
        (if integration?
          1
          (array-length tests))]
      (while (< tltest-reporter.suite-reported expected)
        (let
          [report : TlTestCaseReport
            (if integration?
              (tltest-integration-case-report
                (& tltest-reporter.suite)
                (NotRun)
                (string.copy reason))
              (tltest-unreached-case-report
                (& (array-ref tests tltest-reporter.suite-reported))
                reason))]
          (tltest-report-case! (& report)))))
    (when
      tltest-reporter.events
      (tltest-summary-event!
        (& tltest-reporter.suite)
        (& tltest-reporter.suite-counts)))
    (when
      (tltest-reporter-junit?)
      (let
        [open : String
          (tltest-junit-suite-open
            (& tltest-reporter.suite)
            (& tltest-reporter.suite-counts)
            (& tltest-reporter.seed))]
        (in-arena
          (tltest-reporter-arena)
          (buf.byte-buf-builder-append-string
            (&mut tltest-reporter.suites)
            open)
          (buf.byte-buf-builder-append-array-range
            (&mut tltest-reporter.suites)
            (& tltest-reporter.cases.slots)
            0
            tltest-reporter.cases.len)
          (buf.byte-buf-builder-append-string
            (&mut tltest-reporter.suites)
            (string.copy (& tltest-junit-suite-close))))
        (set! tltest-reporter.cases.len 0)))
    (set! tltest-reporter.suite-open false)))

;; A failed command with no failed case still reports an error case, so a
;; report never looks successful for a nonzero exit.
(define (tltest-command-failure-report [status : i64] [started? : bool]) : TlTestCaseReport
  (TlTestCaseReport
    "typelisp test"
    ""
    0
    (SpawnError)
    (str_cat.str-cat
      (if started?
        "typelisp test failed (exit status "
        "typelisp test failed before running tests (exit status ")
      (string.int->string status)
      ")")
    ""
    false
    status
    -1
    (NoOutput)))

;; `<testsuite>` holding only the command-failure case.
(define (tltest-junit-command-failure-suite
  [report : (& TlTestCaseReport)]
  [ordinal : i64]) : String
  (let
    [counts : TlTestStatusCounts (tltest-status-counts-new)]
    (tltest-status-counts-add! (&mut counts) report)
    (tltest-junit-suite-xml
      "typelisp test"
      (& counts)
      ""
      (& (tltest-junit-case-xml ordinal "typelisp test" report false)))))

;; A command that fails before discovery still publishes a valid report.
(define (tltest-junit-command-failure [status : i64]) : String
  (let
    [report : TlTestCaseReport (tltest-command-failure-report status false)]
    [counts : TlTestStatusCounts (tltest-status-counts-new)]
    (tltest-status-counts-add! (&mut counts) (& report))
    (tltest-junit-document
      (& counts)
      (& (tltest-junit-command-failure-suite (& report) 0)))))

;; Write the document as its header, the rendered suites and the footer.
(define (tltest-junit-write
  [path : (& str)]
  [header : (& str)]
  [suites : (& bytes)]
  [footer : (& str)]) : io.ResultIoUnit
  (match (io.try-write-file path (byte_buf.str-as-bytes header))
    [(OkIoUnit)
      (match (io.try-append-file path suites)
        [(OkIoUnit) (io.try-append-file path (byte_buf.str-as-bytes footer))]
        [(ErrIoUnit error) (ErrIoUnit error)])]
    [(ErrIoUnit error) (ErrIoUnit error)]))

;; Publish the JUnit file through a sibling temporary and an atomic replace.
;; A failed write or rename removes the temporary and fails the command.
(define (tltest-junit-publish
  [path : (& str)]
  [header : (& str)]
  [suites : (& bytes)]
  [footer : (& str)]) : bool
  (let
    [temporary : String
      (str_cat.str-cat
        (string.copy path)
        ".tmp-"
        (string.int->string (fs.process-id)))]
    [failure : String
      (match (tltest-junit-write (& temporary) header suites footer)
        [(ErrIoUnit error) (io.error-message error)]
        [(OkIoUnit)
          (match (fs.try-atomic-replace (& temporary) path)
            [(ErrIoUnit error) (io.error-message error)]
            [(OkIoUnit) ""])])]
    (if (string.eq (& failure) "")
      true
      (begin
        (match (fs.try-remove-file-if-exists (& temporary))
          [_ unit])
        (events.report-error
          (str_cat.str-cat
            "test: failed to write JUnit report "
            (string.copy path)
            ": "
            failure
            "\n"))
        false))))

(define (tltest-reporter-failed-cases) : i64
  (+
    tltest-reporter.counts.fail
    tltest-reporter.counts.crash
    tltest-reporter.counts.timeout
    tltest-reporter.counts.spawn-error))

;; Emit the overall summary, publish the JUnit report, and release the
;; reporter arena. A failed event stream fails the command before the report
;; is published. Returns the command status.
(define (tltest-reporter-finish! [command-status : i64]) : i64
  (if (tltest-reporter-active?)
    (let
      [status : i64 command-status]
      (when
        (and tltest-reporter.events tltest-reporter.started)
        (tltest-summary-event! "" (& tltest-reporter.counts)))
      (when (and (= status 0) (!= events.event-write-status 0)) (set! status 1))
      (when
        (tltest-reporter-junit?)
        (unless
          (if tltest-reporter.started
            (begin
              (when
                (and (!= status 0) (= (tltest-reporter-failed-cases) 0))
                (let
                  [report : TlTestCaseReport
                    (tltest-command-failure-report status true)]
                  [suite : String
                    (tltest-junit-command-failure-suite
                      (& report)
                      tltest-reporter.next)]
                  (tltest-status-counts-add!
                    (&mut tltest-reporter.counts)
                    (& report))
                  (in-arena
                    (tltest-reporter-arena)
                    (buf.byte-buf-builder-append-string
                      (&mut tltest-reporter.suites)
                      suite))))
              (tltest-junit-publish
                (& tltest-reporter.junit-path)
                (& (tltest-junit-document-open (& tltest-reporter.counts)))
                (__tl_bytes-view
                  tltest-reporter.suites.slots
                  0
                  tltest-reporter.suites.len)
                (& tltest-junit-document-close)))
            (let
              [document : String
                (if (= status 0)
                  (tltest-junit-document (& tltest-reporter.counts) "")
                  (tltest-junit-command-failure status))]
              (tltest-junit-publish
                (& tltest-reporter.junit-path)
                (& document)
                (byte_buf.str-as-bytes "")
                "")))
          (set! status 1)))
      (let
        [owner : arena.Arena (tltest-reporter-arena)]
        (set! tltest-reporter.owner 0)
        (unsafe
          (arena.destroy owner)))
      status)
    command-status))

(define (tltest-print-case-failure [test : (& InlineTest)] [reason : String])
  (:cold) : unit
  (io.print-error (tltest-failed-line test))
  (unless
    (string.eq reason "")
    (io.print-error (str_cat.str-cat "  " reason "\n"))))

(define (tltest-report-case-start [test : (& InlineTest)])
  (:cold) : unit
  (io.print-error (tltest-running-line test))
  (match test
    [(Case _ _ _ _ _ _ _ _ _ _ _ expected)
      (unless
        (string.eq expected "")
        (io.print-error
          (str_cat.str-cat "  should-fail: " (string.copy expected) "\n")))]))

(define (tltest-forward-report-output
  [report : (& TlTestCaseReport)]
  [write-status : (&mut i64)])
  (:cold) : unit
  (match (& report.output)
    [(Captured output) (tltest-forward-case-streams output write-status)]
    [(NoOutput) unit]))

;; Human rendering of one inline case report. Captured streams are forwarded
;; between the start line and the outcome lines when `forward?` holds.
(define (tltest-print-case-report
  [test : (& InlineTest)]
  [report : (& TlTestCaseReport)]
  [forward? : bool]
  [write-status : (&mut i64)])
  (:cold) : unit
  (tltest-report-case-start test)
  (when forward? (tltest-forward-report-output report write-status))
  (match report.status
    [(Pass) (io.print-error (tltest-ok-line test))]
    [(ShouldFail)
      (io.print-error
        (str_cat.str-cat "expected failure " (string.copy (& report.name)) "\n"))
      (io.stderr-write (byte_buf.str-as-bytes (& report.detail)))]
    [_
      (tltest-print-case-failure test (string.copy (& report.reason)))
      (match report.status
        [(Fail)
          (when
            report.assertion
            (io.stderr-write (byte_buf.str-as-bytes (& report.detail)))
            (io.print-error
              (cdiag.compiler-diagnostic-tool-message
                (TestFailure)
                (string.concat3-borrowed
                  "test: inline test failed in "
                  (& report.path)
                  "\n"))))]
        [(Crash)
          (when
            (>= report.exit-code 0)
            (tltest-report-child-status report.exit-code ""))]
        [_ unit])]))

(define (tltest-captured-case-report
  [report : TlTestCaseReport]
  [output : process.ProcessCapturedOutput]) : TlTestCaseReport
  (let
    [captured : TlTestCaseReport report]
    (set! captured.output (Captured output))
    captured))

;; Build the report for one isolated child outcome.
(define (tltest-selected-case-report
  [test : (& InlineTest)]
  [outcome : TlTestChildOutcome]
  [milliseconds : i64]
  [duration : i64])
  (:cold) : TlTestCaseReport
  (let
    [report : TlTestCaseReport
      (match outcome
        [(Exited output completion)
          (let
            [status : i64 output.status]
            [report : TlTestCaseReport
              (match completion
                [(Complete message exceeded?)
                  (tltest-completed-case-report
                    test
                    status
                    (& message)
                    exceeded?)]
                [_
                  (tltest-case-report
                    test
                    (Crash)
                    (str_cat.str-cat
                      "missing or invalid completion (exit "
                      (string.int->string status)
                      ")"))])]
            (set! report.exit-code status)
            (tltest-captured-case-report report output))]
        [(TimedOut output _)
          (tltest-captured-case-report
            (tltest-case-report
              test
              (Timeout)
              (str_cat.str-cat
                "timed out after "
                (string.int->string milliseconds)
                " ms"))
            output)]
        [(OutputLimited output _)
          (let
            [reason : String (tltest-output-limit-message (& output))]
            (tltest-captured-case-report
              (tltest-case-report test (Fail) reason)
              output))]
        [(InfrastructureFailed message)
          (tltest-case-report test (SpawnError) message)])]
    (set! report.duration-ms duration)
    report))

(define (tltest-render-selected-case
  [test : (& InlineTest)]
  [outcome : TlTestChildOutcome]
  [milliseconds : i64]
  [duration : i64]
  [settings : (& TestExecutionSettings)]
  [write-status : (&mut i64)])
  (:cold) : TlTestStatus
  (let
    [report : TlTestCaseReport
      (tltest-selected-case-report test outcome milliseconds duration)]
    (tltest-print-case-report
      test
      (& report)
      (tltest-show-case-output?
        settings
        (tltest-status-failed? (& report.status)))
      write-status)
    (tltest-report-case! (& report))
    report.status))

(define (tltest-run-selected-case
  [test : (& InlineTest)]
  [files : (& build_run_core.SourceToolTempFiles)]
  [target : be_state.CompilerBackendTarget]
  [source : (& str)]
  [file : i64]
  [ordinal : i64]
  [milliseconds : i64]
  [settings : (& TestExecutionSettings)])
  (:cold) : TlTestStatus
  (let
    [write-status : i64 0]
    [start : i64 (time.ms-or (time.monotonic-ms) -1)]
    [outcome : TlTestChildOutcome
      (tltest-run-harness-child
        (tltest-run-command files target source)
        file
        ordinal
        0
        false
        milliseconds)]
    [result : TlTestStatus
      (tltest-render-selected-case
        test
        outcome
        milliseconds
        (tltest-elapsed-ms start (time.ms-or (time.monotonic-ms) -1))
        settings
        (&mut write-status))]
    (cli_option.cli-tool-check-stdout write-status)
    result))

(defstruct TlTestCaseTotals
  (passed i64)
  (failed i64)
  (expected i64)
  (ignored i64)
  (slow-skipped i64)
  (timed-out i64)
  (not-run i64))

(define (tltest-case-summary [totals : (& TlTestCaseTotals)] [count : i64])
  (:cold) : unit
  (io.print-error
    (str_cat.str-cat
      "TypeLisp tests: "
      (string.int->string totals.passed)
      " passed; "
      (string.int->string totals.failed)
      " failed; "
      (string.int->string totals.ignored)
      " ignored; "
      (string.int->string totals.slow-skipped)
      " slow-skipped; "
      (string.int->string count)
      " total\nTypeLisp test outcomes: "
      (string.int->string totals.expected)
      " expected-failed; "
      (string.int->string totals.timed-out)
      " timed-out; "
      (string.int->string totals.not-run)
      " not-run\n")))

(define (tltest-count-case!
  [totals : (&mut TlTestCaseTotals)]
  [result : TlTestStatus])
  (:cold) : unit
  (match result
    [(Pass) (+= totals.passed 1)]
    [(ShouldFail) (+= totals.expected 1)]
    [(or (Fail) (Crash) (SpawnError)) (+= totals.failed 1)]
    [(Timeout) (+= totals.timed-out 1)]
    [(Ignored) (+= totals.ignored 1)]
    [(SlowSkipped) (+= totals.slow-skipped 1)]
    [(NotRun) (+= totals.not-run 1)]))

;; Report a case that never starts and count it in the human totals.
(define (tltest-report-unstarted-case!
  [report : TlTestCaseReport]
  [totals : (&mut TlTestCaseTotals)])
  (:cold) : unit
  (tltest-report-case! (& report))
  (tltest-count-case! totals report.status))

;; Terminal capture and the parent view are released before rewinding.
;; Only the scalar counters survive this case's reporting allocations.
(define (tltest-run-selected-case-in-arena
  [test : (& InlineTest)]
  [files : (& build_run_core.SourceToolTempFiles)]
  [target : be_state.CompilerBackendTarget]
  [source : (& str)]
  [file : i64]
  [ordinal : i64]
  [milliseconds : i64]
  [settings : (& TestExecutionSettings)]
  [totals : (&mut TlTestCaseTotals)])
  (:cold) : unit
  (let
    [mark : arena.ArenaMark (arena.mark)]
    (tltest-count-case!
      totals
      (tltest-run-selected-case
        test
        files
        target
        source
        file
        ordinal
        milliseconds
        settings))
    (unsafe
      (arena.rewind mark))))

(define (tltest-run-selected-file
  [tests : (& tests (__tl_dyn-array InlineTest))]
  [files : (& build_run_core.SourceToolTempFiles)]
  [target : be_state.CompilerBackendTarget]
  [source : (& str)]
  [file : i64]
  [settings : (& TestExecutionSettings)])
  (:cold) : i64
  (let
    [totals : TlTestCaseTotals (TlTestCaseTotals 0 0 0 0 0 0 0)]
    [count : i64 (array-length tests)]
    [budget-exhausted? : bool false]
    (for [ordinal (iterator.range 0 count)]
      (let
        [test : (& tests InlineTest) (& (array-ref tests ordinal))]
        (match test
          [(Case _ _ _ _ _ _ _ _ _ selection override _)
            (match selection
              [(Run)
                (let
                  [remaining : i64 (tltest-suite-remaining settings)]
                  (cond
                    [(<= remaining 0)
                      (set! budget-exhausted? true)
                      (tltest-report-unstarted-case!
                        (tltest-case-report
                          test
                          (NotRun)
                          "suite budget exhausted")
                        (&mut totals))]
                    [(and
                        settings.fail-fast
                        (> (+ totals.failed totals.timed-out) 0))
                      (tltest-report-unstarted-case!
                        (tltest-case-report test (NotRun) "fail-fast")
                        (&mut totals))]
                    [else
                      (tltest-run-selected-case-in-arena
                        test
                        files
                        target
                        source
                        file
                        ordinal
                        (tltest-case-milliseconds settings override remaining)
                        settings
                        (&mut totals))]))]
              [_
                (tltest-report-unstarted-case!
                  (tltest-skip-case-report test)
                  (&mut totals))])])))
    (when
      budget-exhausted?
      (io.print-error "test: suite budget exhausted or clock unavailable\n"))
    (tltest-case-summary (& totals) count)
    (if (or budget-exhausted? (> (+ totals.failed totals.timed-out) 0))
      1
      0)))

(define (tltest-report-legacy-cases
  [tests : (& tests (__tl_dyn-array InlineTest))]
  [cases : (& cases (__tl_dyn-array harness.LegacyCaseResult))]
  [active : i64]
  [termination : (& str)]
  [active-status : TlTestStatus])
  (:cold) : i64
  (let
    [count : i64 (array-length tests)]
    [totals : TlTestCaseTotals (TlTestCaseTotals 0 0 0 0 0 0 0)]
    [write-status : i64 0]
    (for [ordinal (iterator.range 0 count)]
      (let
        [test : (& tests InlineTest) (& (array-ref tests ordinal))]
        (match test
          [(Case _ _ _ _ _ _ _ _ _ selection _ _)
            (match selection
              [(Run)
                (cond
                  [(= ordinal active)
                    (let
                      [report : TlTestCaseReport
                        (tltest-case-report
                          test
                          active-status
                          (string.copy termination))]
                      (tltest-print-case-report
                        test
                        (& report)
                        false
                        (&mut write-status))
                      (tltest-report-case! (& report))
                      (tltest-count-case! (&mut totals) report.status))]
                  [(and
                      (< ordinal (array-length cases))
                      (> (array-ref cases ordinal).status 0))
                    (let
                      [result : (& cases harness.LegacyCaseResult)
                        (& (array-ref cases ordinal))]
                      [report : TlTestCaseReport
                        (tltest-completed-case-report
                          test
                          (- result.status 1)
                          (& result.message)
                          result.message-overflow)]
                      (tltest-print-case-report
                        test
                        (& report)
                        false
                        (&mut write-status))
                      (tltest-report-case! (& report))
                      (tltest-count-case! (&mut totals) report.status))]
                  [else
                    (tltest-report-unstarted-case!
                      (tltest-case-report test (NotRun) "not reached")
                      (&mut totals))])]
              [_
                (tltest-report-unstarted-case!
                  (tltest-skip-case-report test)
                  (&mut totals))])])))
    (when
      (and (< active 0) (not (string.eq termination "")))
      (io.print-error (str_cat.str-cat "test: " (string.copy termination) "\n")))
    (tltest-case-summary (& totals) count)
    (if (or
      (> (+ totals.failed totals.timed-out) 0)
      (not (string.eq termination "")))
      1
      (if (> totals.not-run 0)
        (begin
          (io.print-error
            "test: completed in-process suite omitted selected cases\n")
          2)
        0))))

(define (tltest-finish-legacy-file
  [tests : (& (__tl_dyn-array InlineTest))]
  [completion : harness.Completion]
  [termination : (& str)]
  [active-status : TlTestStatus])
  (:cold) : i64
  (match completion
    [(LegacyComplete results)
      (tltest-report-legacy-cases
        tests
        (& results)
        -1
        termination
        active-status)]
    [(LegacyIncomplete active results)
      (tltest-report-legacy-cases
        tests
        (& results)
        active
        termination
        active-status)]
    [_
      (tltest-report-legacy-cases
        tests
        (& (__tl_make-array harness.LegacyCaseResult 0))
        -1
        termination
        active-status)]))

(define (tltest-run-legacy-file
  [tests : (& tests (__tl_dyn-array InlineTest))]
  [files : (& build_run_core.SourceToolTempFiles)]
  [target : be_state.CompilerBackendTarget]
  [source : (& str)]
  [file : i64]
  [settings : (& TestExecutionSettings)]
  [write-status : (&mut i64)])
  (:cold) : i64
  (for [ordinal (iterator.range 0 (array-length tests))]
    (match (& (array-ref tests ordinal))
      [(Case _ _ _ _ _ _ _ _ _ (Run) override _)
        (when
          (> override 0)
          (tltest-print-case-failure
            (& (array-ref tests ordinal))
            ":timeout-ms requires process isolation")
          (return 1))]
      [_ unit]))
  (let
    [remaining : i64 (tltest-suite-remaining settings)]
    (when
      (<= remaining 0)
      (return
        (tltest-finish-legacy-file
          tests
          (Missing)
          "suite budget exhausted or clock unavailable"
          (Fail))))
    (match (tltest-run-harness-child
      (tltest-run-command files target source)
      file
      -1
      (array-length tests)
      settings.fail-fast
      remaining)
      [(Exited output completion)
        (let
          [status : i64 output.status]
          [completed? : bool
            (match (& completion)
              [(LegacyComplete _) true]
              [_ false])]
          (when
            (tltest-show-case-output?
              settings
              (or (not completed?) (!= status 0)))
            (tltest-forward-case-streams (& output) write-status))
          (if completed?
            (tltest-finish-legacy-file tests completion "" (Fail))
            (let
              [message : String
                (str_cat.str-cat
                  "missing or invalid completion (exit "
                  (string.int->string status)
                  ")")]
              (tltest-finish-legacy-file tests completion (& message) (Crash))
              (tltest-report-child-status status "")
              2)))]
      [(TimedOut output completion)
        (when
          (tltest-show-case-output? settings true)
          (tltest-forward-case-streams (& output) write-status))
        (tltest-finish-legacy-file
          tests
          completion
          "in-process suite timed out"
          (Timeout))]
      [(OutputLimited output completion)
        (when
          (tltest-show-case-output? settings true)
          (tltest-forward-case-streams (& output) write-status))
        (let
          [message : String (tltest-output-limit-message (& output))]
          (tltest-finish-legacy-file tests completion (& message) (Fail)))]
      [(InfrastructureFailed message)
        (tltest-finish-legacy-file tests (Missing) (& message) (SpawnError))
        2])))

(define (tltest-summarize-not-run [tests : (& (__tl_dyn-array InlineTest))])
  (:cold) : i64
  (let
    [count : i64 (array-length tests)]
    [ignored : i64 (tltest-selection-counts tests 1)]
    [slow-skipped : i64 (tltest-selection-counts tests 2)]
    [totals : TlTestCaseTotals
      (TlTestCaseTotals
        0
        0
        0
        ignored
        slow-skipped
        0
        (- (- count ignored) slow-skipped))]
    (tltest-case-summary (& totals) count)
    0))

(define (tltest-run-linked-file
  [tests : (& tests (__tl_dyn-array InlineTest))]
  [files : (& build_run_core.SourceToolTempFiles)]
  [target : be_state.CompilerBackendTarget]
  [source : (& str)]
  [file : i64]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (if invocation.execution.halted
    (tltest-summarize-not-run tests)
    (let
      [write-status : i64 0]
      [status : i64
        (if invocation.execution.in-process
          (tltest-run-legacy-file
            tests
            files
            target
            source
            file
            (& invocation.execution)
            (&mut write-status))
          (tltest-run-selected-file
            tests
            files
            target
            source
            file
            (& invocation.execution)))]
      (cli_option.cli-tool-check-stdout write-status)
      (when
        (and invocation.execution.fail-fast (!= status 0))
        (set! invocation.execution.halted true))
      (if invocation.execution.halted
        1
        status))))

(define (tltest-harness-lower-mode
  [target : be_state.CompilerBackendTarget]
  [backend-mode : be_state.CompilerBackendMode])
  (:cold) : lower.CompilerLowerMode
  (driver.compiler-driver-lower-mode-for-target target backend-mode))

;; Version 1 limits. Retained executables are charged after the linker closes
;; them. The linker can transiently exceed the byte cap by one executable.
(define (tltest-stage-limits-v1 [target : be_state.CompilerBackendTarget]) : TlTestStageLimits
  (match target
    [(Linux) (TlTestStageLimits 2048 2147483648 4)]
    [(Windows) (TlTestStageLimits 2048 1073741824 1)]))

(define (tltest-effective-jobs
  [requested : i64]
  [runnable : i64]
  [workers : i64]
  [ceiling : i64]) : i64
  (let
    [limit : i64
      (cond
        [(= requested -1)
          (if (< workers ceiling)
            workers
            ceiling)]
        [(= requested 0) 1]
        [else requested])]
    (if (< runnable limit)
      runnable
      limit)))

(define (tltest-count-runnable [tests : (& (__tl_dyn-array InlineTest))]) : i64
  (let
    [count : i64 0]
    (for [ordinal (iterator.range 0 (array-length tests))]
      (match (& (array-ref tests ordinal))
        [(Case _ _ _ _ _ _ _ _ _ (Run) _ _) (+= count 1)]
        [_ unit]))
    count))

(define (tltest-stage-fits?
  [limits : (& TlTestStageLimits)]
  [count : i64]
  [used : i64]
  [size : i64]) : bool
  (and
    (>= count 0)
    (< count limits.executables)
    (>= used 0)
    (<= used limits.bytes)
    (>= size 0)
    (<= size (- limits.bytes used))))

(define (tltest-stage-remove-file [path : (& str)]) : bool
  (let
    [attempt : i64 0]
    [removed? : bool false]
    (while (and (not removed?) (< attempt 5))
      (match (fs.try-remove-file-if-exists path)
        [(OkIoUnit) (set! removed? true)]
        [(ErrIoUnit error)
          (+= attempt 1)
          (if (< attempt 5)
            (let
              [_slept (time.sleep-ms 15)]
              unit)
            (io.print-error
              (str_cat.str-cat
                "test: cleanup failed: "
                (string.copy path)
                ": "
                (io.error-message error)
                "\n")))]))
    removed?))

(define (tltest-stage-remove-dir [path : (& str)]) : bool
  (let
    [attempt : i64 0]
    [removed? : bool false]
    (while (and (not removed?) (< attempt 5))
      (match (fs.try-remove-dir-if-exists path)
        [(OkIoUnit) (set! removed? true)]
        [(ErrIoUnit error)
          (+= attempt 1)
          (if (< attempt 5)
            (let
              [_slept (time.sleep-ms 15)]
              unit)
            (io.print-error
              (str_cat.str-cat
                "test: cleanup failed: "
                (string.copy path)
                ": "
                (io.error-message error)
                "\n")))]))
    removed?))

(define (tltest-stage-clean-files
  [files : (& build_run_core.SourceToolTempFiles)]) : bool
  (let
    [clean? : bool (tltest-stage-remove-file (& files.asm))]
    (unless (tltest-stage-remove-file (& files.obj)) (set! clean? false))
    (unless (tltest-stage-remove-file (& files.bin)) (set! clean? false))
    ;; Remove linker/debug sidecars (e.g. Windows .pdb/.ilk) inside the owned temp dir.
    (match (fs.try-read-dir (& files.dir))
      [(OkIoStringVector entries)
        (for [index (iterator.range 0 (fs.string-vector-len (& entries)))]
          (let
            [name : String (fs.string-vector-get (& entries) index "")]
            [full : String (fs.path-join (& files.dir) (& name))]
            (unless (tltest-stage-remove-file (& full)) (set! clean? false))))]
      [(ErrIoStringVector _) unit])
    (and (tltest-stage-remove-dir (& files.dir)) clean?)))

(define (tltest-stage-clean! [stage : (& stage TlTestStaging)]) : bool
  (let
    [clean? : bool true]
    (for [index (iterator.range 0 (array-length stage.files))]
      (unless
        (tltest-stage-clean-files (& (array-ref stage.files index)))
        (set! clean? false)))
    clean?))

(define (tltest-stage-executable
  [stage : (&mut TlTestStaging)]
  [files : (& build_run_core.SourceToolTempFiles)]
  [target : be_state.CompilerBackendTarget]) : i64
  (let
    [metadata : fs.FsFileMetadataProbe (fs.file-metadata-probe (& files.bin))]
    [size : i64
      (if (and
        (= metadata.status io.io-status-ok)
        (= metadata.kind fs.fs-file-kind-regular-code))
        metadata.size
        -1)]
    [index : i64 (array-length stage.files)]
    [asm-removed? : bool (tltest-stage-remove-file (& files.asm))]
    [obj-removed? : bool (tltest-stage-remove-file (& files.obj))]
    (unless
      (and
        asm-removed?
        obj-removed?
        (tltest-stage-fits? (& stage.limits) index stage.bytes size))
      (io.print-error
        (str_cat.str-cat
          "test: could not retain staged executable "
          (string.copy (& files.bin))
          (if (< size 0)
            " (size query failed)\n"
            " (staging limit or cleanup failure)\n")))
      (let
        [_cleaned? : bool (tltest-stage-clean-files files)]
        (return -1)))
    (in-arena
      stage.owner
      (__tl_array-push!
        stage.files
        (build_run_core.SourceToolTempFiles
          (string.copy (& files.dir))
          (string.copy (& files.asm))
          (string.copy (& files.obj))
          (string.copy (& files.bin)))))
    (+= stage.bytes size)
    (set! stage.target target)
    index))

(define (tltest-stage-add-group!
  [stage : (&mut TlTestStaging)]
  [artifact : i64]
  [source : (& str)]
  [file-token : i64]
  [integration? : bool]
  [tests : (& (__tl_dyn-array InlineTest))]) : unit
  (in-arena
    stage.owner
    (let
      [copied : (__tl_dyn-array InlineTest) (__tl_make-array InlineTest 0)]
      (for [index (iterator.range 0 (array-length tests))]
        (__tl_array-push!
          copied
          (clone-inline-test (& (array-ref tests index)))))
      (__tl_array-push!
        stage.groups
        (TlTestStagedGroup
          artifact
          (string.copy source)
          file-token
          integration?
          copied)))))

(define tltest-stream-limit : i64
  1048576)

(defenum TlTestResultChannel
  (:cleanup tltest-close-result-channel)
  (NoChannel)
  (Channel harness.ParentChannel (:owned)))

(defenum TlTestSlotState
  (:cleanup tltest-clean-slot-state)
  (Empty)
  (Running process.ProcessChild (:owned) TlTestResultChannel (:owned))
  (Ready TlTestChildOutcome))

(defstruct TlTestSlot
  (owner i64)
  (started-ms i64)
  ;; When the outcome became ready, so durations ignore render-order waits.
  (finished-ms i64)
  (budget-ms i64)
  (ready bool)
  (state (MutPtr TlTestSlotState) (:opaque)))

(defstruct TlTestOrdinal
  (group i64)
  (local i64))

(defstruct TlTestScheduler
  (selected (__tl_dyn-array TlTestOrdinal))
  (slots (__tl_dyn-array TlTestSlot))
  (jobs i64)
  (launched i64)
  (rendered i64)
  (wave-end i64)
  (failed-wave bool)
  (stop-launch bool)
  (exhausted bool)
  (write-status i64))

(define (tltest-slot-launch
  [group : (& TlTestStagedGroup)]
  [artifact : (& build_run_core.SourceToolTempFiles)]
  [target : be_state.CompilerBackendTarget]
  [ordinal : i64]
  [limits : (& process.ProcessCaptureLimits)]) : TlTestSlotState
  (let
    [command : process.ProcessCommand
      (tltest-run-command artifact target (& group.source))]
    (if group.integration
      (match (process.start-bounded command limits)
        [(OkProcessChild child) (Running child (NoChannel))]
        [(ErrProcessChild error)
          (Ready (InfrastructureFailed (process.error-message error)))])
      (let
        [parent : harness.ParentChannel
          (harness.open-parent-channel group.file-token ordinal 0 false)]
        (match (unsafe
          (process.start-test-harness command (&mut parent) limits))
          [(OkProcessChild child) (Running child (Channel parent))]
          [(ErrProcessChild error)
            (harness.cleanup-parent-channel parent)
            (Ready (InfrastructureFailed (process.error-message error)))])))))

(define (tltest-slot-start
  [group : (& TlTestStagedGroup)]
  [artifact : (& build_run_core.SourceToolTempFiles)]
  [target : be_state.CompilerBackendTarget]
  [ordinal : i64]
  [budget : i64]
  [limits : (& process.ProcessCaptureLimits)]) : TlTestSlot
  (let
    [handle : i64 (arena.raw-handle (arena.make))]
    [owner : arena.Arena
      (unsafe
        (arena.from-raw-handle handle))]
    [started : i64 (time.ms-or (time.monotonic-ms) -1)]
    (in-arena
      owner
      (let
        [state : TlTestSlotState
          (if (< started 0)
            (Ready (InfrastructureFailed "monotonic clock unavailable"))
            (tltest-slot-launch group artifact target ordinal limits))]
        [ready? : bool
          (match (& state)
            [(Ready _) true]
            [_ false])]
        [storage : (__tl_dyn-array i64)
          (__tl_make-array
            i64
            (/ (+ (comptime (size-of (type TlTestSlotState))) 7) 8))]
        (unsafe
          (let
            [address : (MutPtr TlTestSlotState)
              (ptr-cast (__tl_array-data storage) : (MutPtr TlTestSlotState))]
            (ptr-write! address (deref (box state)))
            (TlTestSlot handle started started budget ready? address)))))))

(define (tltest-slot-remaining [slot : (& TlTestSlot)]) : i64
  (tltest-time-remaining slot.started-ms slot.budget-ms))

(define (tltest-slot-completion
  [channel : (& TlTestResultChannel)]
  [status : i64]) : harness.Completion
  (match channel
    [(NoChannel) (Missing)]
    [(Channel parent) (harness.parent-completion parent status)]))

;; The arena owns this single state cell, and the scheduler is its sole
;; reader and writer. Taking it transfers both native owners to the caller.
(unsafe
  (define (tltest-take-slot-state [cell : (MutPtr TlTestSlotState)]) : TlTestSlotState
    (unsafe
      (let
        [state : TlTestSlotState (ptr-read cell)]
        (ptr-write! cell (TlTestSlotState.Empty))
        state))))

(define (tltest-slot-timeout
  [running : process.ProcessChild]
  [channel : (& TlTestResultChannel)]
  [clock-valid? : bool]) : TlTestChildOutcome
  (with
    ([child running process.cleanup-process-child])
    (match (process.terminate-and-wait-capture (&mut child))
      [(ProcessCaptureReady output)
        (if clock-valid?
          (let
            [completion : harness.Completion
              (tltest-slot-completion channel output.status)]
            (TimedOut output completion))
          (InfrastructureFailed "monotonic clock unavailable"))]
      [(ProcessCaptureOutputLimit output) (OutputLimited output (Missing))]
      [(ProcessCaptureWaitErr failure)
        (InfrastructureFailed (tltest-capture-failure failure))]
      [(ProcessCaptureTimeout pending)
        (process.cleanup-process-child pending)
        (InfrastructureFailed
          "process: termination did not settle the test child")])))

;; Polling transfers the original child authority and replaces its box.
;; A pending poll leaves no allocations behind in the slot's result arena.
(define (tltest-slot-observe! [slot : (&mut TlTestSlot)] [wait-ms : i64]) : unit
  (in-arena
    (unsafe
      (arena.from-raw-handle slot.owner))
    (let
      [remaining : i64 (tltest-slot-remaining slot)]
      [mark : arena.ArenaMark (arena.mark)]
      (match (unsafe
        (tltest-take-slot-state slot.state))
        [(Running child channel)
          (let
            [observed : process.ProcessCaptureWaitResult
              (process.wait-for-capture
                (&mut child)
                (cond
                  [(<= remaining 0) 0]
                  [(< remaining wait-ms) remaining]
                  [else wait-ms]))]
            (set! slot.ready true)
            (match observed
              [(ProcessCaptureTimeout running)
                (process.cleanup-process-child child)
                (if (<= remaining 0)
                  (let
                    [outcome : TlTestChildOutcome
                      (tltest-slot-timeout running (& channel) (= remaining 0))]
                    (tltest-close-result-channel channel)
                    (unsafe
                      (ptr-write! slot.state (TlTestSlotState.Ready outcome))))
                  (begin
                    (set! slot.ready false)
                    (unsafe
                      (ptr-write!
                        slot.state
                        (TlTestSlotState.Running running channel))
                      (arena.rewind mark))))]
              [(ProcessCaptureReady output)
                (let
                  [completion : harness.Completion
                    (tltest-slot-completion (& channel) output.status)]
                  (process.cleanup-process-child child)
                  (tltest-close-result-channel channel)
                  (unsafe
                    (ptr-write!
                      slot.state
                      (TlTestSlotState.Ready (Exited output completion)))))]
              [(ProcessCaptureOutputLimit output)
                (process.cleanup-process-child child)
                (tltest-close-result-channel channel)
                (unsafe
                  (ptr-write!
                    slot.state
                    (TlTestSlotState.Ready (OutputLimited output (Missing)))))]
              [(ProcessCaptureWaitErr failure)
                (process.cleanup-process-capture-wait-result
                  (process.terminate-and-wait-capture (&mut child)))
                (process.cleanup-process-child child)
                (tltest-close-result-channel channel)
                (unsafe
                  (ptr-write!
                    slot.state
                    (TlTestSlotState.Ready
                      (InfrastructureFailed (tltest-capture-failure failure)))))])
            (when
              slot.ready
              (set! slot.finished-ms (time.ms-or (time.monotonic-ms) -1))))]
        [(Ready outcome)
          (unsafe
            (ptr-write! slot.state (TlTestSlotState.Ready outcome)))]
        [(Empty) unit]))))

(define (tltest-scheduler-fill!
  [queue : (&mut queue TlTestScheduler)]
  [stage : (& stage TlTestStaging)]
  [settings : (& TestExecutionSettings)]
  [limits : (& process.ProcessCaptureLimits)]) : unit
  (let
    [end : i64
      (if settings.fail-fast
        (begin
          (when
            (= queue.rendered queue.wave-end)
            (when queue.failed-wave (set! queue.stop-launch true))
            (set! queue.wave-end (+ queue.rendered queue.jobs)))
          queue.wave-end)
        (+ queue.rendered queue.jobs))]
    (while (and
      (not queue.stop-launch)
      (= queue.write-status 0)
      (< queue.launched end)
      (< queue.launched (array-length queue.selected)))
      (let
        [remaining : i64 (tltest-suite-remaining settings)]
        (when
          (<= remaining 0)
          (set! queue.exhausted true)
          (set! queue.stop-launch true)
          (return unit))
        (let
          [item : TlTestOrdinal (array-ref queue.selected queue.launched)]
          [group : (& stage TlTestStagedGroup)
            (& (array-ref stage.groups item.group))]
          [override : i64
            (if group.integration
              0
              (match (& (array-ref group.tests item.local))
                [(Case _ _ _ _ _ _ _ _ _ _ milliseconds _) milliseconds]))]
          [slot : TlTestSlot
            (tltest-slot-start
              group
              (& (array-ref stage.files group.artifact))
              (be_state.clone-compiler-backend-target (& stage.target))
              item.local
              (tltest-case-milliseconds settings override remaining)
              limits)]
          (when
            (and settings.fail-fast slot.ready)
            (set! queue.stop-launch true))
          (set! (array-ref queue.slots (% queue.launched queue.jobs)) slot)
          (+= queue.launched 1))))))

;; There is no portable wait-any API. Poll each occupied slot in ordinal
;; order, then wait on one live child for at most 10 ms or the nearest deadline.
(define (tltest-scheduler-await! [queue : (&mut queue TlTestScheduler)]) : unit
  (let
    [head : i64 (% queue.rendered queue.jobs)]
    (while (not (array-ref queue.slots head).ready)
      (let
        [wait-ms : i64 10]
        (for [ordinal (iterator.range queue.rendered queue.launched)]
          (let
            [slot : (&mut queue TlTestSlot)
              (&mut (array-ref queue.slots (% ordinal queue.jobs)))]
            (unless slot.ready (tltest-slot-observe! slot 0))
            (unless
              slot.ready
              (let
                [remaining : i64 (tltest-slot-remaining slot)]
                (when (< remaining wait-ms) (set! wait-ms remaining))))))
        (when
          (and (> wait-ms 0) (not (array-ref queue.slots head).ready))
          (tltest-slot-observe! (&mut (array-ref queue.slots head)) wait-ms))))))

(define (tltest-integration-report
  [source : (& str)]
  [outcome : TlTestChildOutcome]
  [milliseconds : i64]
  [duration : i64]) : TlTestCaseReport
  (let
    [report : TlTestCaseReport
      (match outcome
        [(Exited output _)
          (let
            [status : i64 output.status]
            [report : TlTestCaseReport
              (if (= status 0)
                (tltest-integration-case-report source (Pass) "")
                (tltest-integration-case-report
                  source
                  (Fail)
                  (str_cat.str-cat "exit status " (string.int->string status))))]
            (set! report.exit-code status)
            (tltest-captured-case-report report output))]
        [(TimedOut output _)
          (tltest-captured-case-report
            (tltest-integration-case-report
              source
              (Timeout)
              (str_cat.str-cat
                "integration timed out after "
                (string.int->string milliseconds)
                " ms"))
            output)]
        [(OutputLimited output _)
          (let
            [reason : String (tltest-output-limit-message (& output))]
            (tltest-captured-case-report
              (tltest-integration-case-report source (Fail) reason)
              output))]
        [(InfrastructureFailed message)
          (tltest-integration-case-report source (SpawnError) message)])]
    (set! report.duration-ms duration)
    report))

(define (tltest-report-stderr-ends-with-newline?
  [report : (& TlTestCaseReport)]) : bool
  (match (& report.output)
    [(Captured output)
      (=
        (byte_buf.get
          (& output.stderr.bytes)
          (- (byte_buf.len (& output.stderr.bytes)) 1)
          (cast 0 : u8))
        (cast 10 : u8))]
    [(NoOutput) false]))

;; Human rendering of an integration program. A nonzero exit reports the
;; child status; the other failures print their reason.
(define (tltest-print-integration-report
  [report : (& TlTestCaseReport)]
  [settings : (& TestExecutionSettings)]
  [write-status : (&mut i64)]) : unit
  (let
    [exited? : bool (>= report.exit-code 0)]
    (when
      (if exited?
        (or
          (not settings.output-policy-set)
          (tltest-show-case-output? settings (!= report.exit-code 0)))
        (tltest-show-case-output? settings true))
      (tltest-forward-report-output report write-status))
    (cond
      [exited?
        (when
          (!= report.exit-code 0)
          (tltest-report-child-status-with-newline
            report.exit-code
            (tltest-report-stderr-ends-with-newline? report)))]
      [else
        (io.print-error
          (str_cat.str-cat "test: " (string.copy (& report.reason)) "\n"))])))

(define (tltest-render-integration
  [source : (& str)]
  [outcome : TlTestChildOutcome]
  [milliseconds : i64]
  [duration : i64]
  [settings : (& TestExecutionSettings)]
  [write-status : (&mut i64)]) : TlTestStatus
  (let
    [report : TlTestCaseReport
      (tltest-integration-report source outcome milliseconds duration)]
    (tltest-print-integration-report (& report) settings write-status)
    (tltest-report-case! (& report))
    report.status))

(define (tltest-group-case-report
  [group : (& TlTestStagedGroup)]
  [local : i64]
  [status : TlTestStatus]
  [reason : String]) : TlTestCaseReport
  (if group.integration
    (tltest-integration-case-report (& group.source) status reason)
    (tltest-case-report (& (array-ref group.tests local)) status reason)))

;; Render the next selected case of `current`, whose index is `local`.
(define (tltest-scheduler-render!
  [queue : (&mut queue TlTestScheduler)]
  [stage : (& stage TlTestStaging)]
  [current : (& stage TlTestStagedGroup)]
  [local : i64]
  [settings : (& TestExecutionSettings)]
  [limits : (& process.ProcessCaptureLimits)]
  [totals : (&mut TlTestCaseTotals)]) : unit
  (tltest-scheduler-fill! queue stage settings limits)
  (if (= queue.rendered queue.launched)
    (tltest-report-unstarted-case!
      (tltest-group-case-report
        current
        local
        (NotRun)
        (if queue.exhausted
          "suite budget exhausted"
          "fail-fast"))
      totals)
    (begin
      (tltest-scheduler-await! queue)
      (let
        [item : TlTestOrdinal (array-ref queue.selected queue.rendered)]
        [group : (& stage TlTestStagedGroup)
          (& (array-ref stage.groups item.group))]
        [slot : (&mut queue TlTestSlot)
          (&mut (array-ref queue.slots (% queue.rendered queue.jobs)))]
        [owner : arena.Arena
          (unsafe
            (arena.from-raw-handle slot.owner))]
        (in-arena
          owner
          (match (unsafe
            (tltest-take-slot-state slot.state))
            [(Ready outcome)
              (let
                [duration : i64
                  (tltest-elapsed-ms slot.started-ms slot.finished-ms)]
                [result : TlTestStatus
                  (if group.integration
                    (tltest-render-integration
                      (& group.source)
                      outcome
                      slot.budget-ms
                      duration
                      settings
                      (&mut queue.write-status))
                    (tltest-render-selected-case
                      (& (array-ref group.tests item.local))
                      outcome
                      slot.budget-ms
                      duration
                      settings
                      (&mut queue.write-status)))]
                (when
                  (tltest-status-failed? (& result))
                  (set! queue.failed-wave true))
                (tltest-count-case! totals result))]
            [(Running child channel)
              (process.cleanup-process-child child)
              (tltest-close-result-channel channel)
              (tltest-report-unstarted-case!
                (tltest-group-case-report
                  group
                  item.local
                  (SpawnError)
                  "scheduler lost the running case")
                totals)]
            [(Empty)
              (tltest-report-unstarted-case!
                (tltest-group-case-report
                  group
                  item.local
                  (SpawnError)
                  "scheduler lost the case outcome")
                totals)]))
        (unsafe
          (arena.destroy owner))
        (+= queue.rendered 1)))))

(define (tltest-run-harness-in-temp
  [source : String]
  [entry-path : String]
  [diagnostic-source : TlTestDiagnosticSource]
  [program : ast.AstProgram]
  [paths : ast.AstDeclPathList]
  [roots : cli_svec.Vec]
  [target : be_state.CompilerBackendTarget]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [inline-harness : bool]
  [tests : (& (__tl_dyn-array InlineTest))]
  [temp-dir : String]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (let
    [lower-state : lower.CompilerLowerState (lower.compiler-lower-state-new)]
    [files : build_run_core.SourceToolTempFiles
      (build_run_core.source-tool-temp-files temp-dir source target)]
    ;; Inline harness infrastructure errors use status 2. Integration programs
    ;; retain their historical 0/1 normalization.
    [failed : i64
      (if inline-harness
        2
        1)]
    [compile-cfgs : sym_i64_env.SymI64Env (tltest-cfgs target invocation)]
    [scope : String
      (compiler_load.compiler-load-prelude-cache-key
        "typecheck-prefix-test-cli"
        (& roots)
        compile-cfgs)]
    [status : i64
      (match (tltest-lower-harness
        lower-state
        (string.copy (& entry-path))
        program
        paths
        (tltest-harness-lower-mode target backend-mode)
        roots
        compile-cfgs
        scope)
        [(Ok ir spans lower-state)
          (let
            [hydrated-ir : ir.CompilerIrProgram
              (tltest-hydrate-and-finish-tli-serial! ir opt-level)]
            [link-inputs : build_run_core.SourceToolLinkInputs
              (build_run_core.source-tool-link-inputs-with-hydrated-archives
                (build_run_core.clone-source-tool-link-inputs
                  (& invocation.compiler.package-link-inputs)))]
            (match (build_run_core.source-tool-link-program
              (build_run_core.SourceToolLinkRequest
                (string.copy (& source))
                (Lowered hydrated-ir spans lower-state inline-harness)
                target
                opt-level
                backend-mode
                invocation.compiler.debug
                link-inputs
                (build_run_core.SourceToolTempFiles
                  (string.copy (& files.dir))
                  (string.copy (& files.asm))
                  (string.copy (& files.obj))
                  (string.copy (& files.bin)))
                "test: failed to write assembly artifact"))
              [(Err message)
                (io.print-error
                  (cdiag.compiler-diagnostic-tool-message (TestHarness) message))
                ;; First error wins: the link failure stands over cleanup.
                (let
                  [_cleanup
                    (build_run_core.source-tool-clean-temp-files files true)]
                  failed)]
              [(Ok)
                (driver.compiler-driver-reset-analysis-state!)
                (cond
                  [invocation.staging.active
                    (let
                      [artifact : i64
                        (tltest-stage-executable
                          (&mut invocation.staging)
                          (& files)
                          target)]
                      (if (< artifact 0)
                        2
                        (begin
                          (tltest-stage-add-group!
                            (&mut invocation.staging)
                            artifact
                            (& source)
                            0
                            (not inline-harness)
                            tests)
                          0)))]
                  [inline-harness
                    (let
                      [status : i64
                        (tltest-run-linked-file
                          tests
                          (& files)
                          target
                          (& source)
                          0
                          invocation)]
                      (build_run_core.source-tool-temp-cleanup-status
                        status
                        (build_run_core.source-tool-clean-temp-files files true)))]
                  [else
                    (match (process.output
                      (tltest-run-command (& files) target (& source)))
                      [(OkProcessOutput output)
                        (build_run_core.source-tool-forward-output output)
                        (let
                          [cleanup : build_run_core.SourceToolCommandStatus
                            (build_run_core.source-tool-clean-temp-files
                              files
                              true)]
                          (build_run_core.source-tool-temp-cleanup-status
                            (if (process.success? (& output))
                              0
                              (begin
                                (tltest-report-child-status
                                  (process.output-status (& output))
                                  (process.output-stderr (& output)))
                                1))
                            cleanup))]
                      [(ErrProcessOutput error)
                        (io.print-error
                          (cdiag.compiler-diagnostic-tool-message
                            (TestHarness)
                            (tltest-run-executable-error-message
                              files.bin
                              files.dir
                              error)))
                        failed])])]))]
        [(Err diag)
          (compiler_load.compiler-load-tli-release!)
          (io.print-error
            (tltest-render-source-diagnostic
              (if (string.eq entry-path "")
                (string.copy (& source))
                entry-path)
              diagnostic-source
              (tltest-harness-compile-diagnostic (deref diag))))
          ;; First error wins: the compile failure stands over cleanup.
          (let
            [_cleanup (build_run_core.source-tool-clean-temp-files files true)]
            failed)])]
    (lower.compiler-lower-state-reset! lower-state)
    (lower.compiler-lower-arena-state-release!
      (lower.compiler-lower-state-arenas lower-state))
    status))

(define (tltest-run-direct-with-entry
  [source : String]
  [entry-path : String]
  [diagnostic-source : TlTestDiagnosticSource]
  [program : ast.AstProgram]
  [paths : ast.AstDeclPathList]
  [roots : cli_svec.Vec]
  [target : String]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [inline-harness : bool]
  [tests : (& (__tl_dyn-array InlineTest))]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (when
    (and
      invocation.staging.active
      (>=
        (array-length invocation.staging.files)
        invocation.staging.limits.executables))
    (io.print-error "test: staged executable count limit exceeded\n")
    (return 2))
  (when
    (and inline-harness invocation.execution.halted)
    (return (tltest-summarize-not-run tests)))
  (match (build_run_core.source-tool-parse-target (string.copy (& target)))
    [(Err message)
      (io.print-error
        (cdiag.compiler-diagnostic-tool-message (ToolUsage) message))
      1]
    [(Ok backend-target)
      (match (build_run_core.source-tool-create-temp-dir "typelisp-test")
        [(Ok temp-dir)
          (let
            [with-runtime : ast.AstProgram
              (tltest-program-with-print-runtime (& program) backend-target)]
            [runtime-paths : ast.AstDeclPathList
              (tltest-paths-with-print-runtime backend-target paths)]
            (match (if inline-harness
              (tltest-add-protocol
                with-runtime
                runtime-paths
                (tltest-cfgs backend-target invocation))
              (match with-runtime
                [(Program decls) (Decls (deref decls) runtime-paths)]))
              [(Decls decls compiled-paths)
                (tltest-run-harness-in-temp
                  source
                  entry-path
                  diagnostic-source
                  (ast.ast-program decls)
                  compiled-paths
                  roots
                  backend-target
                  opt-level
                  backend-mode
                  inline-harness
                  tests
                  temp-dir
                  invocation)]))]
        [(Err message)
          (io.print-error
            (cdiag.compiler-diagnostic-tool-message
              (TestHarness)
              (str_cat.str-cat "test: failed to create temp dir: " message)))
          1])]))

(define (tltest-run-direct
  [source : String]
  [program : ast.AstProgram]
  [paths : ast.AstDeclPathList]
  [roots : cli_svec.Vec]
  [target : String]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [tests : (& (__tl_dyn-array InlineTest))]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (tltest-run-direct-with-entry
    (string.copy (& source))
    (string.copy (& source))
    (TlTestDiagnosticSource source (sym_i64_env.sym-i64-empty))
    program
    paths
    roots
    target
    opt-level
    backend-mode
    true
    tests
    invocation))

(define (tltest-no-tests-check
  [source : String]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [roots : cli_svec.Vec]
  [target : be_state.CompilerBackendTarget]
  [invocation : (& TestInvocation)])
  (:cold) : i64
  (let
    [cache-scope : String
      (compiler_load.compiler-load-prelude-cache-key
        "typecheck-prefix-test-cli"
        (& roots)
        (tltest-cfgs target invocation))]
    (match (compiler_typecheck_api.typecheck-compiler-program-with-paths-cache
      (ast.ast-program decls)
      paths
      roots
      (tltest-cfgs target invocation)
      cache-scope)
      [(ResultCompilerTypecheck.Ok _)
        (cli_option.cli-tool-write-report
          "TypeLisp test typecheck passed: 0 test(s)\n")
        0]
      [(ResultCompilerTypecheck.Err diag)
        (io.print-error
          (driver.compiler-driver-render-source-diagnostic
            (tltest-diagnostic-with-source-fallback
              source
              (cdiag.compiler-diagnostic-list-first (deref diag)))))
        1])))

(define (tltest-inline-marker-boundary?
  [source : (& source str)]
  [idx : i64]
  [n : i64]) : bool
  (if (>= idx n)
    true
    (let
      [c : char (string.string-ref source idx)]
      (or (= c ' ') (= c '\t') (= c '\n') (= c '\r') (= c ')')))))

(define (tltest-inline-marker-at?
  [source : (& source str)]
  [idx : i64]
  [n : i64]) : bool
  (and
    (<= (+ idx 5) n)
    (= (string.string-ref source idx) '(')
    (= (string.string-ref source (+ idx 1)) 't')
    (= (string.string-ref source (+ idx 2)) 'e')
    (= (string.string-ref source (+ idx 3)) 's')
    (= (string.string-ref source (+ idx 4)) 't')
    (tltest-inline-marker-boundary? source (+ idx 5) n)))

(define (tltest-source-has-inline-tests-from
  [source : (& source str)]
  [idx : i64]
  [n : i64]
  [line-open : bool]) : bool
  (let
    [i : i64 idx]
    [open : bool line-open]
    [found : bool false]
    (while (and (not found) (< i n))
      (let
        [c : char (string.string-ref source i)]
        (cond
          [(and open (or (= c '\n') (= c '\r')))
            (+= i 1)
            (set! open true)]
          [(and open (or (= c ' ') (= c '\t')))
            (+= i 1)
            (set! open true)]
          [(and open (tltest-inline-marker-at? source i n)) (set! found true)]
          [(or (= c '\n') (= c '\r'))
            (+= i 1)
            (set! open true)]
          [else
            (+= i 1)
            (set! open false)])))
    found))

(define (tltest-text-has-inline-tests? [text : (& str)]) : bool
  (tltest-source-has-inline-tests-from text 0 (string.string-length text) true))

(defenum TltestInlineDiscovery
  (Readable bool)
  (Unreadable))

(define (tltest-discover-inline-tests [path : (& str)]) : TltestInlineDiscovery
  (with-scratch
    (match (compiler_load.compiler-load-try-read-file-text path)
      [(OkIoString text) (Readable (tltest-text-has-inline-tests? (& text)))]
      [(ErrIoString _) (Unreadable)])))

(define (tltest-scan-source-for-inline-tests?
  [source : (& str)]
  [required : bool]) : bool
  (with-scratch
    (match (compiler_load.compiler-load-try-read-file-text source)
      [(OkIoString text) (tltest-text-has-inline-tests? (& text))]
      [(ErrIoString error)
        (if required
          (cli_option.cli-tool-panic-read error)
          false)])))

(define (tltest-source-has-inline-tests? [source : (& str)]) : bool
  (tltest-scan-source-for-inline-tests? source true))

;; Optional preflight leaves source read diagnostics to the actual load.
(define (tltest-readable-source-has-inline-tests? [source : (& str)]) : bool
  (tltest-scan-source-for-inline-tests? source false))

(define (tltest-package-tests-prefix [manifest-dir : (& str)])
  (:cold) : String
  (str_cat.str-cat
    (compiler_load.compiler-load-normalize-path
      (package_source_core.package-source-root-join
        (string.copy manifest-dir)
        "tests"))
    "/"))

(define (tltest-package-test-source?
  [source : (& source str)]
  [tests-prefix : (& tests-prefix str)])
  (:cold) : bool
  (source_text.starts-with?
    (compiler_load.compiler-load-normalize-path source)
    tests-prefix))

(define (tltest-package-tests-subdir-prefix
  [tests-prefix : (& str)]
  [name : String])
  (:cold) : String
  (string.concat3-borrowed tests-prefix name "/"))

(define (tltest-package-manifest-managed-integration? [tests-prefix : (& str)])
  (:cold) : bool
  (let
    [integration-prefix : String
      (tltest-package-tests-subdir-prefix tests-prefix "integration")]
    [manifest-dir : String (str_cat.str-cat integration-prefix "manifest.d")]
    (match (fs.try-file-kind (& manifest-dir))
      [(OkFsFileKind kind) (fs.file-kind-directory? kind)]
      [(ErrFsFileKind _) false])))

;; Dedicated gates own these top-level corpora. Exclude them before descent so
;; discovery never accumulates their fixture paths in the integration list.
(define (tltest-package-reserved-test-dirs [manifest-managed : bool])
  (:cold) : (Array String 10)
  (array
    "fixtures"
    "format_golden"
    "golden"
    "inline"
    "no-libc"
    "public-tools"
    "safety"
    "spmd"
    "tlci"
    (if manifest-managed
      "integration"
      "")))

(define (tltest-package-reserved-fixture-source?
  [source : (& str)]
  [tests-prefix : (& str)]
  [manifest-managed : bool])
  (:cold) : bool
  (let
    [normalized : String (compiler_load.compiler-load-normalize-path source)]
    [dirs : (Array String 10)
      (tltest-package-reserved-test-dirs manifest-managed)]
    (any? [dir (& dirs)]
      (and
        (not (string.eq dir ""))
        (source_text.starts-with?
          normalized
          (tltest-package-tests-subdir-prefix
            (& (string.copy tests-prefix))
            (string.copy dir)))))))

(define (tltest-package-integration-source?
  [source : (& str)]
  [tests-prefix : (& str)])
  (:cold) : bool
  (let
    [manifest-managed : bool
      (tltest-package-manifest-managed-integration?
        (& (string.copy tests-prefix)))]
    (not
      (tltest-package-reserved-fixture-source?
        source
        tests-prefix
        manifest-managed))))

(define (tltest-decls-have-main? [decls : (& ast.AstDeclList)])
  (:cold) : bool
  (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
    (when
      (tltest-main-decl? (ast.ast-decl-list-ref-borrowed decls index))
      (return true)))
  false)

(define (tltest-package-source-line [source : (& str)] [count : i64])
  (:cold) : String
  (str_cat.str-cat
    "TypeLisp test file: "
    (string.copy source)
    " ("
    (string.int->string count)
    " test(s))\n"))

(define (tltest-package-summary-line
  [mode : TestMode]
  [file-count : i64]
  [test-count : i64]
  [list-only : bool])
  (:cold) : String
  (if list-only
    (str_cat.str-cat
      "TypeLisp package tests listed: "
      (string.int->string test-count)
      " test(s) in "
      (string.int->string file-count)
      " file(s)\n")
    (match mode
      [(Check)
        (str_cat.str-cat
          "TypeLisp package test typecheck passed: "
          (string.int->string test-count)
          " test(s) in "
          (string.int->string file-count)
          " file(s)\n")]
      [(Run)
        (str_cat.str-cat
          "TypeLisp package tests passed: "
          (string.int->string test-count)
          " test(s) in "
          (string.int->string file-count)
          " file(s)\n")])))

(define (tltest-package-run-one
  [source : String]
  [diagnostic-source : TlTestDiagnosticSource]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [test-mode : TestMode]
  [backend-target : be_state.CompilerBackendTarget]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [invocation : (&mut TestInvocation)])
  (:cold) : ResultTestPackageTotals
  (match (tltest-build-file-harness
    (& source)
    (& decls)
    (& paths)
    invocation
    (not (tltest-check-mode? test-mode)))
    [(Harness program harness-paths count tests)
      (if invocation.tool.list-only
        (let
          [listed : i64 (tltest-list-loaded source decls paths invocation)]
          (Ok
            (if (= listed 0)
              0
              1)
            listed))
        (if (= count 0)
          (begin
            (if (tltest-selection-set? invocation)
              unit
              (io.print-error
                (cdiag.compiler-diagnostic-tool-message
                  (TestHarness)
                  (str_cat.str-cat
                    "test: discovered inline test marker but no inline tests in "
                    source
                    "\n"))))
            (if (tltest-selection-set? invocation)
              (Ok 0 0)
              (Err 1)))
          (begin
            (unless
              invocation.staging.active
              (cli_option.cli-tool-write-report
                (tltest-package-source-line (& source) count)))
            (let
              [status : i64
                (match test-mode
                  [(Check)
                    (tltest-check-only
                      source
                      diagnostic-source
                      program
                      harness-paths
                      count
                      backend-target
                      roots
                      invocation)]
                  [(Run)
                    (tltest-run-direct-with-entry
                      (string.copy (& source))
                      source
                      diagnostic-source
                      program
                      harness-paths
                      roots
                      target
                      opt-level
                      backend-mode
                      true
                      (& tests)
                      invocation)])]
              (if (= status 0)
                (Ok 1 count)
                (if (and (= status 1) (not (tltest-check-mode? test-mode)))
                  (Failed 1 count 1)
                  (Err status)))))))]))

(define (tltest-package-integration-selected?
  [source : (& source str)]
  [invocation : (& TestInvocation)])
  (:cold) : bool
  (if invocation.tool.name-exact-set
    (string.eq source invocation.tool.name-exact)
    (if invocation.tool.name-filter-set
      (string.contains source (& invocation.tool.name-filter))
      true)))

(define (tltest-package-selected-integration-sources
  [sources : cli_svec.Vec]
  [tests-prefix : (& str)]
  [invocation : (& TestInvocation)])
  (:cold) : cli_svec.Vec
  (let
    [selected : cli_svec.Vec (cli_svec.new)]
    (for [index (iterator.range 0 (cli_svec.len (& sources)))]
      (let
        [source : String (cli_svec.get (& sources) index "")]
        (if (and
          (tltest-package-integration-source? (& source) tests-prefix)
          (tltest-package-integration-selected? source invocation))
          (cli_svec.push-ref! (&mut selected) source)
          unit)))
    (tltest-shuffle-string-vec! (&mut selected) invocation)
    selected))

(define (tltest-write-integration-header [source : (& str)]) : unit
  (cli_option.cli-tool-write-report
    (string.concat3-borrowed "TypeLisp integration test file: " source "\n")))

(define (tltest-package-run-integration
  [source : String]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [roots : cli_svec.Vec]
  [run : (& TlTestPackageRun)]
  [target : be_state.CompilerBackendTarget]
  [invocation : (&mut TestInvocation)])
  (:cold) : ResultTestPackageTotals
  (unless
    invocation.staging.active
    (tltest-write-integration-header (& source)))
  (unless
    (tltest-decls-have-main? (& decls))
    (when
      invocation.staging.active
      (tltest-write-integration-header (& source)))
    (io.print-error
      (cdiag.compiler-diagnostic-tool-message
        (TestHarness)
        (string.concat3-borrowed
          "test: integration test file has no main: "
          (& source)
          "\n")))
    (return (Err 1)))
  (let
    [diagnostic-source : TlTestDiagnosticSource
      (tltest-diagnostic-source (string.copy (& source)) (& decls) (& paths))]
    (match (& run.test-mode)
      [(Run)
        (let
          [header-source : String (string.copy (& source))]
          [status : i64
            (tltest-run-direct-with-entry
              source
              ""
              diagnostic-source
              (ast.ast-program decls)
              paths
              roots
              (string.copy (& run.target))
              run.opt-level
              (be_state.clone-compiler-backend-mode (& run.backend-mode))
              false
              (& (__tl_make-array InlineTest 0))
              invocation)]
          (if (= status 0)
            (Ok 1 1)
            (begin
              (when
                invocation.staging.active
                (tltest-write-integration-header (& header-source)))
              (Err status))))]
      [(Check)
        (let
          [cfgs : sym_i64_env.SymI64Env (tltest-cfgs target invocation)]
          [scope : String
            (compiler_load.compiler-load-prelude-cache-key
              "typecheck-prefix-test-cli"
              (& roots)
              cfgs)]
          (match (compiler_typecheck_api.typecheck-compiler-program-with-paths-cache
            (ast.ast-program decls)
            paths
            roots
            cfgs
            scope)
            [(ResultCompilerTypecheck.Ok _) (Ok 1 1)]
            [(ResultCompilerTypecheck.Err diag)
              (io.print-error
                (tltest-render-source-diagnostic
                  source
                  diagnostic-source
                  (cdiag.compiler-diagnostic-list-first (deref diag))))
              (Err 1)]))])))

(defstruct TlTestPackageRun
  (target String)
  (roots cli_svec.Vec)
  (opt-level i64)
  (backend-mode be_state.CompilerBackendMode)
  (test-mode TestMode)
  (backend-target be_state.CompilerBackendTarget)
  (manifest-dir String)
  (owner String)
  (deps compiler_load.CompilerPkgDeps))

(define (tltest-package-run-source
  [source : String]
  [run : (& TlTestPackageRun)]
  [integration? : bool]
  [invocation : (&mut TestInvocation)])
  (:cold) : ResultTestPackageTotals
  (if integration?
    (begin
      (unless
        (tltest-package-integration-selected? source invocation)
        (return (Ok 0 0)))
      (when
        invocation.tool.list-only
        (cli_option.cli-tool-write-report (str_cat.str-cat source "\n"))
        (return (Ok 1 1))))
    (unless (tltest-source-has-inline-tests? (& source)) (return (Ok 0 0))))
  (let
    [roots : cli_svec.Vec
      (if integration?
        (cli_svec.clone-vec (& run.roots))
        (tltest-source-roots (& source) (cli_svec.clone-vec (& run.roots))))]
    [backend-target : be_state.CompilerBackendTarget
      (be_state.clone-compiler-backend-target (& run.backend-target))]
    [test-mode : TestMode
      (match (& run.test-mode)
        [(Run) (Run)]
        [(Check) (Check)])]
    [cfgs : sym_i64_env.SymI64Env (tltest-cfgs backend-target invocation)]
    [target-cfg : target_cfg.CompilerTargetCfg
      (compiler_check_core.compiler-check-target-from-cfgs cfgs)]
    (match (tltest-package-open-tli-and-deps!
      (& source)
      target-cfg
      (& roots)
      (& run.manifest-dir)
      (& run.deps)
      cfgs
      (tltest-graph-cfgs target-cfg invocation)
      (& invocation.compiler.graph-roots)
      run.opt-level
      (not (tltest-check-mode? test-mode)))
      [(Err diag)
        (tltest-package-release-tli-and-deps!)
        (io.print-error
          (compiler_load.compiler-load-render-package-diagnostic (deref diag)))
        (Err 1)]
      [(Ok)
        (let
          [result : ResultTestPackageTotals
            (match (driver.compiler-driver-load-package-file-with-runtime-owned-cfg
              (string.copy (& source))
              (cli_svec.clone-vec (& roots))
              (string.copy (& run.manifest-dir))
              (string.copy (& run.owner))
              (compiler_load.clone-compiler-pkg-deps (& run.deps))
              true
              cfgs)
              [(Err diag)
                (io.print-error
                  (str_cat.str-cat
                    (if integration?
                      "test: integration test source failed: "
                      "test: package source failed: ")
                    source))
                (io.print-error
                  (driver.compiler-driver-render-source-diagnostic (deref diag)))
                (Err 1)]
              [(Ok decls paths _ _)
                (if integration?
                  (tltest-package-run-integration
                    source
                    decls
                    paths
                    roots
                    run
                    backend-target
                    invocation)
                  (tltest-package-run-one
                    (compiler_load.compiler-load-package-owned-path
                      (string.copy (& run.owner))
                      (& run.manifest-dir)
                      (& roots)
                      (string.copy (& source)))
                    (tltest-diagnostic-source source (& decls) (& paths))
                    (string.copy (& run.target))
                    roots
                    run.opt-level
                    (be_state.clone-compiler-backend-mode (& run.backend-mode))
                    test-mode
                    backend-target
                    decls
                    paths
                    invocation))])]
          (tltest-package-release-tli-and-deps!)
          result)])))

;; A test entry borrows its inputs from the caller and owns every temporary
;; compiler carrier. Serial selectors are a scoped compatibility bridge: they
;; are restored before the entry owner is destroyed, including failure exits.
(defstruct TlTestEntry
  (owner arena.Arena)
  (parent-load compiler_load.CompilerLoadSessionState)
  (parent-default compiler_load.CompilerLoadSessionState)
  (parent-job tc_core.TcJobState))

(define (tltest-entry-new)
  (:cold) : TlTestEntry
  (let
    [owner : arena.Arena (arena.make)]
    [parent-load : compiler_load.CompilerLoadSessionState
      (compiler_load.compiler-load-serial-test-session-state)]
    ;; Save the canonical parent session before reusing the default slot.
    [parent-default : compiler_load.CompilerLoadSessionState
      (compiler_load.compiler-load-session-state-shared-view
        (& (array-ref compiler_load.compiler-load-default-session-state 0)))]
    [parent-job : tc_core.TcJobState (tc_core.tc-serial-job-state)]
    [profile : pkg_profile.PackageProfile
      (compiler_load.compiler-load-session-package-profile (& parent-load))]
    [entry-load : compiler_load.CompilerLoadSessionState
      (in-arena
        owner
        (compiler_load.compiler-load-session-state-new-for-invocation
          (& parent-load)))]
    [entry-job : tc_core.TcJobState (in-arena owner (tc_core.tc-job-state-new))]
    [pools : ast.AstNodePoolContext
      (driver.compiler-driver-state-new-checked-lower-pools)]
    (compiler_load.compiler-load-session-state-use! (& entry-load))
    (compiler_load.compiler-load-default-session-state-set!
      (compiler_load.compiler-load-serial-test-session-state))
    (compiler_load.compiler-load-session-set-package-profile!
      (compiler_load.compiler-load-serial-test-session-state)
      profile)
    (compiler_load.compiler-load-session-cache-enable!)
    (compiler_load.compiler-load-session-program-cache-disable!)
    (tc_core.tc-serial-job-state-set! (tc_core.TcJobState entry-job.address))
    (driver.compiler-driver-inherit-error-limit!
      (tc_core.tc-serial-job-state)
      parent-job)
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    (TlTestEntry owner parent-load parent-default parent-job)))

(define (tltest-entry-finish [entry : TlTestEntry] [result : i64])
  (:cold) : i64
  (in-arena
    entry.owner
    (let
      [pools : ast.AstNodePoolContext
        (ast.ast-node-pool-context-capture-active)]
      ;; Reset walkers can inspect entry-owned values. Their replacement
      ;; empty carriers also belong here; no selector retains them below.
      (driver.compiler-driver-reset-file-state!)
      ;; `compiler-driver-reset-file-state!` recreates `tc-entry-hidden-arena`;
      ;; release it immediately so isolated batch entries retain no hidden arena.
      (tc_core.tc-entry-hidden-names-release!)
      ;; Retire this entry's parse-origin arena now; otherwise it stays live
      ;; until the next entry's first parse resets the standalone storage.
      (parser.compiler-parse-standalone-origin-reset!)
      ;; Single-program caches would otherwise hold this entry's typecheck index
      ;; and register-allocation call facts until the next program replaces them.
      (tc_core.tc-bare-variant-index-release!)
      (regalloc.compiler-reg-clear-c-memory-call-names!)
      (compiler_load.compiler-load-session-state-dotted-path-cache-reset!
        (compiler_load.compiler-load-serial-test-session-state))
      (compiler_load.compiler-load-session-fresh-reset!)
      (tc_core.tc-job-state-retire-owned-storage! (tc_core.tc-serial-job-state))
      (driver.compiler-driver-state-destroy-uncommitted-pools! pools)))
  (tc_core.tc-serial-job-state-set! entry.parent-job)
  (compiler_load.compiler-load-default-session-state-set! entry.parent-default)
  (if (array-ref entry.parent-load.intern-state-ready 0)
    (compiler_load.compiler-load-session-state-restore! entry.parent-load)
    (compiler_load.compiler-load-session-state-use! entry.parent-load))
  (unsafe
    (arena.destroy entry.owner))
  (driver.compiler-driver-clear-last-hydrated-archive-path!)
  result)

(define (tltest-package-run-source-isolated-count
  [source : String]
  [run : (& TlTestPackageRun)]
  [integration? : bool]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (let
    [entry : TlTestEntry (tltest-entry-new)]
    [result : i64
      (in-arena
        entry.owner
        (driver.compiler-driver-reset-file-state!)
        (match (tltest-package-run-source source run integration? invocation)
          [(Ok _ tests) tests]
          [(Failed _ tests _) (- 0 (+ tltest-failed-count-offset tests))]
          [(Err status) (- 0 status)]))]
    (tltest-entry-finish entry result)))

(define (tltest-package-run-sources
  [sources : (& cli_svec.Vec)]
  [tests-prefix : (& str)]
  [run : (& TlTestPackageRun)]
  [integration? : bool]
  [invocation : (&mut TestInvocation)])
  (:cold) : ResultTestPackageTotals
  (let
    [files : i64 0]
    [tests : i64 0]
    [failed : i64 0]
    (for [index (iterator.range 0 (cli_svec.len sources))]
      (let
        [source : String (cli_svec.get sources index "")]
        (when
          (if integration?
            (tltest-package-integration-source? (& source) tests-prefix)
            (not (tltest-package-test-source? source tests-prefix)))
          (let
            [count : i64
              (tltest-package-run-source-isolated-count
                source
                run
                integration?
                invocation)]
            (cond
              [(<= count (- 0 tltest-failed-count-offset))
                (+= files 1)
                (+= tests (- (- 0 count) tltest-failed-count-offset))
                (+= failed 1)]
              [(< count 0) (return (Err (- 0 count)))]
              [(> count 0)
                (+= files 1)
                (+= tests count)]
              [else unit])))))
    (if (= failed 0)
      (Ok files tests)
      (Failed files tests failed))))

(define (tltest-package-failed-summary-line
  [file-count : i64]
  [test-count : i64]
  [failed-file-count : i64])
  (:cold) : String
  (str_cat.str-cat
    "TypeLisp package tests failed: "
    (string.int->string failed-file-count)
    " of "
    (string.int->string file-count)
    " file(s) failed; "
    (string.int->string test-count)
    " test(s)\n"))

(define (tltest-package-finish
  [test-mode : TestMode]
  [file-count : i64]
  [test-count : i64]
  [failed-file-count : i64]
  [invocation : (& TestInvocation)])
  (:cold) : i64
  (if (= failed-file-count 0)
    (begin
      (cli_option.cli-tool-write-report
        (tltest-package-summary-line
          test-mode
          file-count
          test-count
          invocation.tool.list-only))
      0)
    (begin
      (cli_option.cli-tool-write-report
        (tltest-package-failed-summary-line
          file-count
          test-count
          failed-file-count))
      1)))

(define (tltest-package-check-entry
  [source-set : (& source-set package_source_core.PackageSourceSet)]
  [roots : (& roots cli_svec.Vec)]
  [backend-target : be_state.CompilerBackendTarget]
  [invocation : (& TestInvocation)])
  (:cold) : i64
  (let
    [entry : TlTestEntry (tltest-entry-new)]
    [status : i64
      (in-arena
        entry.owner
        (driver.compiler-driver-reset-file-state!)
        (match (compiler_check_core.compiler-check-package-entry-file-with-roots-and-cfg
          (compiler_load.compiler-load-normalize-path
            (compiler_load.compiler-load-join-root-path
              (string.copy (& source-set.manifest-dir))
              (string.copy (& source-set.manifest.entry))))
          (cli_svec.clone-vec roots)
          (string.copy (& source-set.manifest-dir))
          (build_run_core.source-tool-package-deps-view
            (& source-set.manifest.deps)
            (package_dep_core.PackageDepContext.NormalContext)
            (build_run_core.source-tool-backend-target-cfg backend-target))
          (match source-set.manifest.kind
            [(CompilerPkgKindBin) true]
            [(CompilerPkgKindLib) false])
          ;; Production checking uses the same target/user cfgs as `check`;
          ;; automatic `test` cfg belongs only to the following harnesses.
          (driver.compiler-driver-target-cfgs
            backend-target
            (target_cfg.compiler-target-user-cfgs (& invocation.compiler.cfgs)))
          (tltest-graph-cfgs
            (compiler_check_core.compiler-check-target-from-cfgs
              (tltest-cfgs backend-target invocation))
            invocation)
          (& invocation.compiler.graph-roots)
          (tc_core.tc-serial-job-state))
          [(Ok _ _ advisories)
            (driver.compiler-driver-print-advisories (& advisories))
            0]
          [(Err diagnostics advisories)
            (driver.compiler-driver-print-advisories (& advisories))
            (let
              [sources : cdiag.CompilerDiagnosticSources
                (driver.compiler-driver-diagnostic-sources-new)]
              (for [index
                (iterator.range
                  0
                  (cdiag.compiler-diagnostic-list-count (deref diagnostics)))]
                (io.print-error
                  (driver.compiler-driver-render-source-diagnostic-from
                    (&mut sources)
                    (cdiag.compiler-diagnostic-list-get
                      (deref diagnostics)
                      index)))))
            1]))]
    (tltest-entry-finish entry status)))

(define (tltest-run-package
  [manifest-path : String]
  [has-manifest : bool]
  [cli-options : cli_option.CliCompileOptions]
  [test-mode : TestMode]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (match (package_source_core.package-source-discover-diagnostic-for
    "test"
    manifest-path
    has-manifest)
    [(Err failure)
      (io.print-error
        (package_source_core.package-source-render-tool-failure failure))
      1]
    [(Ok source-set)
      (let
        [resolved : compiler_load.ResolvedCompilerConfig
          (compiler_load.compiler-pkg-resolve-root-config
            (& source-set.manifest.settings)
            (& source-set.manifest-dir)
            (& cli-options))]
        (unless
          (build_run_core.source-tool-validate-package-target-cfg
            (& source-set.manifest-path)
            (& resolved.values))
          (return 1))
        (set! cli-options.paths.debug-info resolved.values.debug)
        (compiler_load.compiler-command-session-finish
          (compiler_load.compiler-command-session-enter-with-manifests
            (& cli-options.paths)
            (compiler_load.compiler-package-acquire-local-manifests
              (& source-set.manifest-path)
              (& source-set.manifest)))
          (tltest-run-package-sources
            source-set
            cli-options
            resolved
            test-mode
            invocation)))]))

(define (tltest-run-package-sources
  [source-set : package_source_core.PackageSourceSet]
  [cli-options : cli_option.CliCompileOptions]
  [resolved : compiler_load.ResolvedCompilerConfig]
  [test-mode : TestMode]
  [invocation : (&mut TestInvocation)]) : i64
  (let
    [manifest (& source-set.manifest)]
    [manifest-dir (& source-set.manifest-dir)]
    [effective : compiler_load.ResolvedCompilerValues resolved.values]
    [target : String
      (cli_option.cli-option-target-name
        (target_cfg.clone-compiler-target-cfg (& effective.target)))]
    [backend-target : be_state.CompilerBackendTarget
      (build_run_core.source-tool-backend-target
        (target_cfg.clone-compiler-target-cfg (& effective.target)))]
    [roots : cli_svec.Vec resolved.stdlib-bindings]
    [opt-level : i64 effective.opt-level]
    [profile : pkg_profile.PackageProfile effective.profile]
    [backend-mode : be_state.CompilerBackendMode
      (build_run_core.source-tool-backend-mode effective.backend-mode)]
    [package-owner : String (string.copy (& manifest.name))]
    [tests-prefix : String (tltest-package-tests-prefix manifest-dir)]
    (unless
      (tltest-host-isa-permits?
        (be_state.clone-compiler-backend-mode (& backend-mode))
        test-mode
        invocation)
      (return 1))
    (when
      invocation.staging.active
      (set! invocation.staging.target backend-target)
      (set! invocation.staging.limits (tltest-stage-limits-v1 backend-target)))
    (set! invocation.compiler.debug effective.debug)
    (set! invocation.compiler.cfgs effective.cfgs)
    (set!
      invocation.compiler.graph-cfgs
      (cli_svec.clone-vec (& cli-options.cfgs)))
    (set!
      invocation.compiler.graph-roots
      (cli_svec.clone-vec (& cli-options.stdlib-roots)))
    (set! invocation.compiler.graph-debug cli-options.debug)
    (compiler_load.compiler-load-session-set-package-profile!
      (compiler_load.compiler-load-serial-test-session-state)
      profile)
    (unless
      invocation.tool.list-only
      (match (build_run_core.source-tool-build-package-deps-only!
        (& source-set.manifest-path)
        (target_cfg.clone-compiler-target-cfg (& effective.target))
        (package_dep_core.PackageDepContext.TestContext)
        (& cli-options)
        (& manifest))
        [(Ok) unit]
        [(Err failure)
          (return
            (build_run_core.source-tool-report-dependency-worker-failure
              failure))])
      (unless
        (tltest-check-mode? test-mode)
        (match (invocation.compiler.package-link-provider
          (cli_option.clone-compiler-invocation-paths (& cli-options.paths))
          (string.copy (& source-set.manifest-path))
          (compiler_load.clone-compiler-pkg-manifest manifest)
          (pkg_profile.clone-package-profile (& profile))
          (be_state.clone-compiler-backend-target (& backend-target)))
          [(Ok inputs) (set! invocation.compiler.package-link-inputs inputs)]
          [(Failed) (return 1)]))
      (let
        [status : i64
          (tltest-package-check-entry
            (& source-set)
            (& roots)
            backend-target
            invocation)]
        (unless (= status 0) (return status))))
    (let
      [excluded : (Array String 10)
        (tltest-package-reserved-test-dirs
          (tltest-package-manifest-managed-integration? (& tests-prefix)))]
      (match (package_source_core.package-source-scan-optional-dir-excluding
        "test"
        (string.copy manifest-dir)
        "tests"
        (cli_svec.new)
        (& excluded))
        [(Err message)
          (io.print-error
            (cdiag.compiler-diagnostic-tool-message (ToolDiscovery) message))
          1]
        [(Ok integrations)
          (let
            [run : TlTestPackageRun
              (TlTestPackageRun
                target
                roots
                opt-level
                backend-mode
                test-mode
                backend-target
                (string.copy manifest-dir)
                package-owner
                (build_run_core.source-tool-package-deps-view
                  (& manifest.deps)
                  (package_dep_core.PackageDepContext.TestContext)
                  (target_cfg.clone-compiler-target-cfg (& effective.target))))]
            [files : i64 0]
            [tests : i64 0]
            [failed : i64 0]
            (match (tltest-package-run-sources
              (& source-set.sources)
              (& tests-prefix)
              (& run)
              false
              invocation)
              [(Ok count test-count)
                (set! files count)
                (set! tests test-count)]
              [(Failed count test-count failed-count)
                (set! files count)
                (set! tests test-count)
                (set! failed failed-count)]
              [(Err status) (return status)])
            (let
              [selected : cli_svec.Vec
                (tltest-package-selected-integration-sources
                  integrations
                  (& tests-prefix)
                  invocation)]
              (match (tltest-package-run-sources
                (& selected)
                (& tests-prefix)
                (& run)
                true
                invocation)
                [(Ok count test-count)
                  (when
                    invocation.staging.active
                    (return
                      (if (> failed 0)
                        1
                        0)))
                  (tltest-package-finish
                    test-mode
                    (+ files count)
                    (+ tests test-count)
                    failed
                    invocation)]
                [(Failed count test-count failed-count)
                  (tltest-package-finish
                    test-mode
                    (+ files count)
                    (+ tests test-count)
                    (+ failed failed-count)
                    invocation)]
                [(Err status) status])))]))))

(define (tltest-run-file-loaded
  [source : String]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [backend-target : be_state.CompilerBackendTarget]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [checking? : bool]
  [batch? : bool]
  [invocation : (&mut TestInvocation)])
  (:cold) : ResultTestFileCheck
  (when
    (and invocation.tool.list-only (not batch?))
    (return (Ok (tltest-list-loaded source decls paths invocation))))
  (match (tltest-build-file-harness
    (& source)
    (& decls)
    (& paths)
    invocation
    (not checking?))
    [(Harness program harness-paths count tests)
      (when
        (and batch? (not invocation.staging.active))
        (cli_option.cli-tool-write-report
          (tltest-package-source-line (& source) count)))
      (when
        invocation.tool.list-only
        (return (Ok (tltest-list-loaded source decls paths invocation))))
      (let
        [status : i64
          (if checking?
            (if (= count 0)
              (tltest-no-tests-check
                source
                decls
                paths
                roots
                backend-target
                invocation)
              (tltest-check-only
                (string.copy (& source))
                (tltest-diagnostic-source source (& decls) (& paths))
                program
                harness-paths
                count
                backend-target
                roots
                invocation))
            (tltest-run-direct
              source
              program
              harness-paths
              roots
              target
              opt-level
              backend-mode
              (& tests)
              invocation))]
        (cond
          [(= status 0) (Ok count)]
          [(and (not checking?) (> count 0) (= status 1)) (Failed count)]
          [else (Err status)]))]))

(define (tltest-run-file-source
  [source : String]
  [target : (& str)]
  [roots : (& cli_svec.Vec)]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [backend-target : be_state.CompilerBackendTarget]
  [checking? : bool]
  [batch? : bool]
  [invocation : (&mut TestInvocation)])
  (:cold) : ResultTestFileCheck
  (let
    [source-roots : cli_svec.Vec
      (if batch?
        (tltest-source-roots (& source) (cli_svec.clone-vec roots))
        (cli_svec.clone-vec roots))]
    [test-cfgs : sym_i64_env.SymI64Env (tltest-cfgs backend-target invocation)]
    (match (tltest-open-stdlib-tli-for-session!
      (& source)
      true
      (driver.compiler-driver-target-cfg-from-backend backend-target)
      (& source-roots)
      test-cfgs
      opt-level
      (not checking?))
      [(Err tli-msg)
        (compiler_load.compiler-load-tli-release!)
        (io.print-error
          (cdiag.compiler-diagnostic-tool-message (ToolDiscovery) tli-msg))
        (Err 1)]
      [(Ok)
        (let
          [result : ResultTestFileCheck
            (match (driver.compiler-driver-load-file-with-runtime
              (string.copy (& source))
              (cli_svec.clone-vec (& source-roots))
              test-cfgs)
              [(Ok decls paths _ _)
                (tltest-run-file-loaded
                  source
                  (string.copy target)
                  source-roots
                  opt-level
                  backend-mode
                  backend-target
                  decls
                  paths
                  checking?
                  batch?
                  invocation)]
              [(Err diag)
                (io.print-error
                  (driver.compiler-driver-render-source-diagnostic (deref diag)))
                (Err 1)])]
          (compiler_load.compiler-load-tli-release!)
          result)])))

(define (tltest-batch-summary-line
  [file-count : i64]
  [test-count : i64]
  [invocation : (& TestInvocation)])
  (:cold) : String
  (if invocation.tool.list-only
    (str_cat.str-cat
      "TypeLisp test batch listed: "
      (string.int->string test-count)
      " test(s) in "
      (string.int->string file-count)
      " file(s)\n")
    (str_cat.str-cat
      "TypeLisp test batch typecheck passed: "
      (string.int->string test-count)
      " test(s) in "
      (string.int->string file-count)
      " file(s)\n")))

(define (tltest-batch-run-summary-line
  [file-count : i64]
  [test-count : i64]
  [failed-file-count : i64])
  (:cold) : String
  (if (= failed-file-count 0)
    (str_cat.str-cat
      "TypeLisp test batch passed: "
      (string.int->string test-count)
      " test(s) in "
      (string.int->string file-count)
      " file(s)\n")
    (str_cat.str-cat
      "TypeLisp test batch failed: "
      (string.int->string failed-file-count)
      " of "
      (string.int->string file-count)
      " file(s) failed; "
      (string.int->string test-count)
      " test(s)\n")))

(define (tltest-run-batch-run-path-ref
  [source : String]
  [target : (& str)]
  [roots : (& cli_svec.Vec)]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [backend-target : be_state.CompilerBackendTarget]
  [checking? : bool]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  ;; Keep every entry's loader pools, harness AST, lowered IR, backend scratch,
  ;; and captured child output inside one destroyable arena. Only the scalar
  ;; test count crosses the boundary.
  (let
    [entry : TlTestEntry (tltest-entry-new)]
    [entry-result : i64
      (in-arena
        entry.owner
        (match (tltest-run-file-source
          source
          target
          roots
          opt-level
          backend-mode
          backend-target
          checking?
          true
          invocation)
          [(Err status) (- 0 status)]
          [(Failed count) (- 0 (+ tltest-failed-count-offset count))]
          [(Ok count) count]))]
    (tltest-entry-finish entry entry-result)))

(define (tltest-run-batch-run-path
  [source : String]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [backend-target : be_state.CompilerBackendTarget]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (tltest-run-batch-run-path-ref
    source
    (& target)
    (& roots)
    opt-level
    backend-mode
    backend-target
    false
    invocation))

(define (tltest-run-batch-run-paths
  [paths : cli_svec.Vec]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [backend-target : be_state.CompilerBackendTarget]
  [checking? : bool]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (let
    [count : i64 (cli_svec.len (& paths))]
    [cursor : i64 0]
    [files : i64 0]
    [tests : i64 0]
    [failed-files : i64 0]
    [fatal-status : i64 0]
    (while (and (= fatal-status 0) (< cursor count))
      (let
        [source : String (cli_svec.get (& paths) cursor "")]
        [entry-result : i64
          (tltest-run-batch-run-path-ref
            (string.copy (& source))
            (& target)
            (& roots)
            opt-level
            backend-mode
            backend-target
            checking?
            invocation)]
        (if (<= entry-result (- 0 tltest-failed-count-offset))
          (begin
            (+= files 1)
            (+= tests (- (- 0 entry-result) tltest-failed-count-offset))
            (+= failed-files 1)
            (+= cursor 1))
          (if (< entry-result 0)
            (begin
              (io.print-error
                (str_cat.str-cat
                  (if checking?
                    "test: batch source failed: "
                    "\ntest: batch source failed: ")
                  source))
              (io.print-error "\n")
              (set! fatal-status (- 0 entry-result)))
            (begin
              (+= files 1)
              (+= tests entry-result)
              (+= cursor 1))))))
    (if (= fatal-status 0)
      (begin
        (unless
          invocation.staging.active
          (cli_option.cli-tool-write-report
            (if checking?
              (tltest-batch-summary-line files tests invocation)
              (tltest-batch-run-summary-line files tests failed-files))))
        (if (= failed-files 0)
          0
          1))
      fatal-status)))

(defenum InlineCombinedLoad
  (:must-use)
  (CombinedLoaded ast.AstDeclList ast.AstDeclPathList)
  (CombinedLoadErr String))

(defenum InlineCombinedCollect
  (CombinedCollect
    ast.AstDeclList
    ast.AstDeclPathList
    (__tl_dyn-array InlineTest)
    (__tl_dyn-array i64)))

(define (tltest-combined-path-absolute? [path : (& path str)])
  (:cold) : bool
  (let
    [n : i64 (string.string-length path)]
    (if (= n 0)
      false
      (let
        [c0 : char (string.string-ref path 0)]
        (or
          (= c0 '/')
          (= c0 '\\')
          (and (>= n 2) (= (string.string-ref path 1) ':')))))))

(define (tltest-combined-absolute-normalized
  [cwd : (& cwd str)]
  [path : (& path str)])
  (:cold) : String
  (let
    [norm : String (compiler_load.compiler-load-normalize-path path)]
    (if (or
      (tltest-combined-path-absolute? (& norm))
      (= (string.string-length cwd) 0))
      norm
      (compiler_load.compiler-load-normalize-path
        (& (compiler_load.compiler-load-join-root-path (string.copy cwd) norm))))))

(define (tltest-combined-path-basename-stem [norm : (& norm str)])
  (:cold) : String
  (let
    [n : i64 (string.string-length norm)]
    [slash : i64 -1]
    [i : i64 (- n 1)]
    (while (and (< slash 0) (>= i 0))
      (let
        [c : char (string.string-ref norm i)]
        (if (or (= c '/') (= c '\\'))
          (set! slash i)
          (-= i 1))))
    (let
      [start : i64 (+ slash 1)]
      [base : String (string.substring norm start (- n start))]
      (if (source_text.ends-with? (& base) ".tl")
        (string.substring (& base) 0 (- (string.string-length (& base)) 3))
        base))))

(define (tltest-combined-synthetic-module-name [index : i64])
  (:cold) : String
  (str_cat.str-cat "__tl_combined_file_mod_" (string.int->string index)))

(define (tltest-combined-canonical-module-name
  [path : (& path str)]
  [cwd : (& cwd str)]
  [roots : (& cli_svec.Vec)]
  [index : i64]
  [used-names : (&mut tltest_name_map.Map)])
  (:cold) : String
  (let
    [norm : String (compiler_load.compiler-load-normalize-path path)]
    [candidate : String
      (cond
        [(compiler_load.compiler-load-stdlib-import? (& norm))
          (compiler_load.compiler-load-canonical-module-id-from-path (& norm))]
        [(source_text.starts-with? (& norm) "src/tests/")
          (tltest-combined-path-basename-stem (& norm))]
        [(source_text.starts-with? (& norm) "src/")
          (let
            [suffix : String
              (string.substring
                (& norm)
                4
                (- (string.string-length (& norm)) 4))]
            (compiler_load.compiler-load-canonical-module-id-from-path
              (& suffix)))]
        [else
          (let
            [abs-norm : String
              (tltest-combined-absolute-normalized cwd (& norm))]
            [root-count : i64 (cli_svec.len roots)]
            [ridx : i64 0]
            [matched : String ""]
            (while (and
              (= (string.string-length (& matched)) 0)
              (< ridx root-count))
              (let
                [root : String (cli_svec.get roots ridx "")]
                [rnorm : String
                  (tltest-combined-absolute-normalized cwd (& root))]
                [prefix : String
                  (compiler_load.compiler-load-join-root-path
                    (string.copy (& rnorm))
                    "")]
                [plen : i64 (string.string-length (& prefix))]
                (when
                  (and
                    (> plen 0)
                    (source_text.starts-with? (& abs-norm) (& prefix)))
                  (let
                    [rel : String
                      (string.substring
                        (& abs-norm)
                        plen
                        (- (string.string-length (& abs-norm)) plen))]
                    (cond
                      [(or
                          (string.eq (& rnorm) "stdlib")
                          (source_text.ends-with? (& rnorm) "/stdlib"))
                        (set!
                          matched
                          (str_cat.str-cat
                            "stdlib."
                            (compiler_load.compiler-load-canonical-module-id-from-path
                              (& rel))))]
                      [(and
                          (or
                            (string.eq (& rnorm) "src")
                            (source_text.ends-with? (& rnorm) "/src"))
                          (source_text.starts-with? (& rel) "tests/"))
                        (set!
                          matched
                          (tltest-combined-path-basename-stem (& rel)))]
                      [else
                        (set!
                          matched
                          (compiler_load.compiler-load-canonical-module-id-from-path
                            (& rel)))]))))
              (+= ridx 1))
            matched)])]
    (if (= (string.string-length (& candidate)) 0)
      (tltest-combined-synthetic-module-name index)
      (let
        [key : i64
          (csym.compiler-symbol-name-id-key
            (ci.intern (string.copy (& candidate))))]
        (if (tltest_name_map.contains? used-names key)
          (tltest-combined-synthetic-module-name index)
          (begin
            (tltest_name_map.insert-if-absent-ref! used-names key 1)
            candidate))))))

(define (tltest-combined-effective-roots
  [paths : (& cli_svec.Vec)]
  [roots : (& cli_svec.Vec)])
  (:cold) : cli_svec.Vec
  (let
    [acc : cli_svec.Vec (cli_svec.clone-vec roots)]
    [count : i64 (cli_svec.len paths)]
    (for [i (iterator.range 0 count)]
      (let
        [source : String (cli_svec.get paths i "")]
        (set! acc (tltest-source-roots (& source) acc))))
    acc))

(define (tltest-combined-register-path-alias!
  [map : (&mut tltest_name_map.Map)]
  [alias : (& alias str)]
  [file-index : i64])
  (:cold) : unit
  (when
    (> (string.string-length alias) 0)
    (let
      [key : i64
        (csym.compiler-symbol-name-id-key (ci.intern (string.copy alias)))]
      [_inserted : bool
        (tltest_name_map.insert-if-absent-ref! map key file-index)]
      unit)))

(define (tltest-combined-target-map
  [paths : (& cli_svec.Vec)]
  [cwd : (& cwd str)]
  [roots : (& cli_svec.Vec)])
  (:cold) : tltest_name_map.Map
  (let
    [count : i64 (cli_svec.len paths)]
    [root-count : i64 (cli_svec.len roots)]
    [map : tltest_name_map.Map
      (tltest_name_map.with-capacity (+ (* count 4) 16))]
    (for [i (iterator.range 0 count)]
      (let
        [source : String (cli_svec.get paths i "")]
        [norm : String (compiler_load.compiler-load-normalize-path (& source))]
        [abs-norm : String (tltest-combined-absolute-normalized cwd (& norm))]
        (tltest-combined-register-path-alias! (&mut map) (& norm) i)
        (tltest-combined-register-path-alias! (&mut map) (& abs-norm) i)
        (when
          (compiler_load.compiler-load-stdlib-import? (& norm))
          (let
            [suffix : String
              (compiler_load.compiler-load-stdlib-suffix (& norm))]
            (match (compiler_load.compiler-load-resolve-stdlib-root
              (& suffix)
              roots)
              [(RootFound resolved)
                (let
                  [res-norm : String
                    (compiler_load.compiler-load-normalize-path (& resolved))]
                  [res-abs : String
                    (tltest-combined-absolute-normalized cwd (& res-norm))]
                  (tltest-combined-register-path-alias!
                    (&mut map)
                    (& res-norm)
                    i)
                  (tltest-combined-register-path-alias!
                    (&mut map)
                    (& res-abs)
                    i))]
              [_ unit])))
        (when
          (source_text.starts-with? (& norm) "src/")
          (let
            [suffix : String
              (string.substring
                (& norm)
                4
                (- (string.string-length (& norm)) 4))]
            (match (compiler_load.compiler-load-resolve-stdlib-root
              (& suffix)
              roots)
              [(RootFound resolved)
                (let
                  [res-norm : String
                    (compiler_load.compiler-load-normalize-path (& resolved))]
                  [res-abs : String
                    (tltest-combined-absolute-normalized cwd (& res-norm))]
                  (tltest-combined-register-path-alias!
                    (&mut map)
                    (& res-norm)
                    i)
                  (tltest-combined-register-path-alias!
                    (&mut map)
                    (& res-abs)
                    i))]
              [_ unit])))
        (for [ridx (iterator.range 0 root-count)]
          (let
            [root : String (cli_svec.get roots ridx "")]
            [root-norm : String
              (compiler_load.compiler-load-normalize-path (& root))]
            [rnorm : String
              (tltest-combined-absolute-normalized cwd (& root-norm))]
            [prefix : String
              (compiler_load.compiler-load-join-root-path
                (string.copy (& rnorm))
                "")]
            [plen : i64 (string.string-length (& prefix))]
            (when
              (and
                (> plen 0)
                (source_text.starts-with? (& abs-norm) (& prefix)))
              (let
                [rel : String
                  (string.substring
                    (& abs-norm)
                    plen
                    (- (string.string-length (& abs-norm)) plen))]
                [root-rel : String
                  (compiler_load.compiler-load-normalize-path
                    (&
                      (compiler_load.compiler-load-join-root-path
                        (string.copy (& root-norm))
                        (string.copy (& rel)))))]
                (tltest-combined-register-path-alias! (&mut map) (& root-rel) i)
                (cond
                  [(or
                      (string.eq (& rnorm) "stdlib")
                      (source_text.ends-with? (& rnorm) "/stdlib"))
                    (tltest-combined-register-path-alias!
                      (&mut map)
                      (& (str_cat.str-cat "stdlib/" (string.copy (& rel))))
                      i)]
                  [(or
                      (string.eq (& rnorm) "src")
                      (source_text.ends-with? (& rnorm) "/src"))
                    (tltest-combined-register-path-alias!
                      (&mut map)
                      (& (str_cat.str-cat "src/" (string.copy (& rel))))
                      i)]
                  [else unit])))))))
    map))

(define (tltest-combined-path-file-index
  [map : (& tltest_name_map.Map)]
  [cwd : (& cwd str)]
  [decl-path : (& decl-path str)])
  (:cold) : i64
  (let
    [norm : String (compiler_load.compiler-load-normalize-path decl-path)]
    [key : i64
      (csym.compiler-symbol-name-id-key (ci.intern (string.copy (& norm))))]
    [found : i64 (tltest_name_map.get-value-or map key -1)]
    (if (>= found 0)
      found
      (let
        [abs-norm : String (tltest-combined-absolute-normalized cwd (& norm))]
        [abs-key : i64 (csym.compiler-symbol-name-id-key (ci.intern abs-norm))]
        (tltest_name_map.get-value-or map abs-key -1)))))

(define (tltest-combined-has-duplicate-paths?
  [paths : (& cli_svec.Vec)]
  [cwd : (& cwd str)])
  (:cold) : bool
  (let
    [count : i64 (cli_svec.len paths)]
    [seen-paths : tltest_name_map.Map
      (tltest_name_map.with-capacity (+ count 8))]
    [dup : bool false]
    [i : i64 0]
    (while (and (not dup) (< i count))
      (let
        [source : String (cli_svec.get paths i "")]
        [abs-norm : String (tltest-combined-absolute-normalized cwd (& source))]
        [key : i64 (csym.compiler-symbol-name-id-key (ci.intern abs-norm))]
        (if (tltest_name_map.contains? (& seen-paths) key)
          (set! dup true)
          (begin
            (tltest_name_map.insert-if-absent-ref! (&mut seen-paths) key 1)
            (+= i 1)))))
    dup))

(define (tltest-combined-seen-held-by-other?
  [seen : (& sym_i64_env.SymI64Env)]
  [target-map : (& tltest_name_map.Map)]
  [cwd : (& cwd str)]
  [module-id : i64]
  [file-index : i64])
  (:cold) : bool
  (let
    [holder : i64 (sym_i64_env.sym-i64-lookup-id-or seen module-id -1)]
    (cond
      [(< holder 0) false]
      [(<= holder 1) true]
      [else
        (let
          [holder-path : String (ci.intern-str holder)]
          (not
            (=
              (tltest-combined-path-file-index target-map cwd (& holder-path))
              file-index)))])))

(define (tltest-combined-load-collided?
  [seen-before : (& sym_i64_env.SymI64Env)]
  [target-map : (& tltest_name_map.Map)]
  [cwd : (& cwd str)]
  [mod-id : i64]
  [file-decls : (& ast.AstDeclList)]
  [file-modules : (& ast.AstDeclModuleList)]
  [file-index : i64])
  (:cold) : bool
  (let
    [decl-len : i64 (ast.ast-decl-list-len file-decls)]
    (cond
      [(= decl-len 0)
        (tltest-combined-seen-held-by-other?
          seen-before
          target-map
          cwd
          mod-id
          file-index)]
      [(and (= decl-len 1) (= (ast.ast-decl-module-list-len file-modules) 1))
        (let
          [loaded-mod-id : i64
            (ast.ast-decl-module-list-get-id file-modules 0 -1)]
          (and
            (>= loaded-mod-id 0)
            (tltest-combined-seen-held-by-other?
              seen-before
              target-map
              cwd
              loaded-mod-id
              file-index)))]
      [else false])))

;; ORIGINS records the pushed block's alias to SRC-DECLS; the caller registers
;; it once the accumulated list stops growing.
(define (tltest-combined-push-decls!
  [dst-decls : (&mut ast.AstDeclList)]
  [dst-paths : (&mut ast.AstDeclPathList)]
  [origins : (&mut parser.CompilerParseDeclOriginAliasVec)]
  [src-decls : ast.AstDeclList]
  [src-paths : ast.AstDeclPathList])
  (:cold) : unit
  (when
    (> (ast.ast-decl-list-len (& src-decls)) 0)
    (parser.compiler-parse-decl-origin-alias-vec-push-key-slot!
      origins
      (ast.ast-decl-list-len dst-decls)
      (ast.ast-decl-list-len (& src-decls))
      (parser.compiler-parse-decl-list-storage-key (& src-decls))
      src-decls.offset
      (ast.ast-decl-list-ref-borrowed (& src-decls) 0)
      false))
  (let
    [cur-decls : ast.AstDeclList src-decls]
    [cur-paths : ast.AstDeclPathList src-paths]
    [done : bool false]
    (while (not done)
      (match (ast.ast-decl-list-step cur-decls)
        [(Nil) (set! done true)]
        [(Cons decl rest-decls)
          (let
            [decl-owner-id : i64
              (ast.ast-decl-path-list-owner-id
                (& cur-paths)
                0
                cbi.compiler-builtin-id-fix-empty)]
            [decl-prov-id : i64
              (ast.ast-decl-path-list-provenance-id
                (& cur-paths)
                0
                decl-owner-id)]
            (match (ast.ast-decl-path-list-step cur-paths)
              [(Cons decl-path rest-paths)
                (ast.ast-decl-list-push dst-decls decl)
                (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                  dst-paths
                  decl-path
                  decl-owner-id
                  decl-prov-id)
                (set! cur-paths rest-paths)]
              [(Nil)
                (ast.ast-decl-list-push dst-decls decl)
                (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                  dst-paths
                  ""
                  decl-owner-id
                  decl-prov-id)
                (set! cur-paths (ast.ast-decl-path-list-new))]))
          (set! cur-decls rest-decls)]))))

(define (tltest-combined-load
  [paths : (& cli_svec.Vec)]
  [cwd : (& cwd str)]
  [effective-roots : (& cli_svec.Vec)]
  [target-map : (& tltest_name_map.Map)]
  [cfgs : sym_i64_env.SymI64Env])
  (:cold) : InlineCombinedLoad
  (when
    (tltest-combined-has-duplicate-paths? paths cwd)
    (return (CombinedLoadErr "duplicate batch path")))
  (match (driver.compiler-driver-load-runtime-prelude-and-profile-state
    (cli_svec.clone-vec effective-roots)
    cfgs
    (profile_state.compiler-profile-state-new))
    [(Err _) (CombinedLoadErr "prelude load failed")]
    [(Ok prelude-decls prelude-paths _ prelude-seen)
      (let
        [acc-decls : ast.AstDeclList (ast.ast-decl-list-new)]
        [acc-paths : ast.AstDeclPathList (ast.ast-decl-path-list-new)]
        [origins : parser.CompilerParseDeclOriginAliasVec
          (parser.compiler-parse-decl-origin-alias-vec-with-capacity
            (+ (cli_svec.len paths) 1))]
        [seen : sym_i64_env.SymI64Env prelude-seen]
        [count : i64 (cli_svec.len paths)]
        [used-names : tltest_name_map.Map
          (tltest_name_map.with-capacity (+ count 16))]
        [err-msg : String ""]
        (tltest-combined-push-decls!
          (&mut acc-decls)
          (&mut acc-paths)
          (&mut origins)
          prelude-decls
          prelude-paths)
        ;; Share surface summaries across the chunk. Load the primary source
        ;; last so its unqualified macro names retain single-file semantics.
        (compiler_load.compiler-load-surface-summary-load-enter!)
        (let
          [cursor : i64 0]
          (while (and (< cursor count) (string.eq err-msg ""))
            (let
              [file-index : i64
                (if (= (+ cursor 1) count)
                  0
                  (+ cursor 1))]
              [source : String (cli_svec.get paths file-index "")]
              [mod-name : String
                (tltest-combined-canonical-module-name
                  (& source)
                  cwd
                  effective-roots
                  file-index
                  (&mut used-names))]
              [mod-id : i64
                (compiler_load.compiler-load-parse-context-name-id (& mod-name))]
              [root-module? : bool
                (and
                  (= file-index 0)
                  (not
                    (compiler_load.compiler-load-seen-module-contains?
                      seen
                      (& mod-name)
                      mod-id))
                  (not
                    (compiler_load.compiler-load-stdlib-import?
                      (compiler_load.compiler-load-normalize-path (& source)))))]
              [fallback : String
                (if root-module?
                  ""
                  (string.copy (& mod-name)))]
              (when
                root-module?
                (ast.ast-decl-list-push
                  (&mut acc-decls)
                  (ast.ast-decl-module-id (tltest-empty-name-id)))
                (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                  (&mut acc-paths)
                  (string.copy (& source))
                  cbi.compiler-builtin-id-fix-empty
                  (compiler_load.compiler-load-source-path-id (& source))))
              (match (compiler_load.compiler-load-file-with-paths-and-roots-expect-cfg-fallback
                (& source)
                seen
                effective-roots
                (No)
                cfgs
                (string.copy (& mod-name))
                (& fallback))
                [(Ok file-decls file-paths file-modules next-seen)
                  (if (tltest-combined-load-collided?
                    (& seen)
                    target-map
                    cwd
                    mod-id
                    (& file-decls)
                    (& file-modules)
                    file-index)
                    (set!
                      err-msg
                      (str_cat.str-cat "module collision for " source))
                    (begin
                      (tltest-combined-push-decls!
                        (&mut acc-decls)
                        (&mut acc-paths)
                        (&mut origins)
                        file-decls
                        file-paths)
                      (set! seen next-seen)))]
                [(Err _)
                  (set! err-msg (str_cat.str-cat "load failed for " source))])
              (+= cursor 1))))
        (compiler_load.compiler-load-surface-summary-load-exit!)
        (parser.compiler-parse-decl-origin-alias-vec-register!
          (& acc-decls)
          (& origins))
        (if (string.eq err-msg "")
          (CombinedLoaded acc-decls acc-paths)
          (CombinedLoadErr err-msg)))]))

(define (tltest-combined-dispatch-tree
  [sel-id : i64]
  [runner-ids : (& (__tl_dyn-array i64))]
  [lo : i64]
  [hi : i64])
  (:cold) : i64
  (if (>= lo hi)
    (ast.ast-node-push (Literal (ast.ast-lit-int 2)))
    (if (= (+ lo 1) hi)
      (ast.ast-expr-if
        (ast.ast-expr-binary
          (Eq)
          (ast.ast-node-push (Var sel-id))
          (ast.ast-node-push (Literal (ast.ast-lit-int lo))))
        (tltest-call-expr-id (array-ref runner-ids lo))
        (ast.ast-node-push (Literal (ast.ast-lit-int 2))))
      (let
        [mid : i64 (+ lo (/ (- hi lo) 2))]
        (ast.ast-expr-if
          (ast.ast-expr-binary
            (Lt)
            (ast.ast-node-push (Var sel-id))
            (ast.ast-node-push (Literal (ast.ast-lit-int mid))))
          (tltest-combined-dispatch-tree sel-id runner-ids lo mid)
          (tltest-combined-dispatch-tree sel-id runner-ids mid hi))))))

(define (tltest-combined-main-decl
  [runner-ids : (& (__tl_dyn-array i64))]
  [file-count : i64])
  (:cold) : ast.AstDecl
  (let
    [name : i64 (ci.intern-generated-name "__tl_comb_sel")]
    (tltest-executable-main
      (tltest-select-local
        name
        (tltest-call-expr-id (tltest-protocol-call-id "selected-file"))
        (tltest-combined-dispatch-tree name runner-ids 0 file-count)))))

(define (tltest-combined-compile-tests
  [paths : (& cli_svec.Vec)]
  [effective-roots : (& cli_svec.Vec)]
  [files : (& build_run_core.SourceToolTempFiles)]
  [per-file-tests : (&mut (__tl_dyn-array (__tl_dyn-array InlineTest)))]
  [first-source : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [backend-target : be_state.CompilerBackendTarget]
  [invocation : (& TestInvocation)]
  [runtime-decls : ast.AstDeclList]
  [runtime-paths : ast.AstDeclPathList]
  [all-tests : (__tl_dyn-array InlineTest)]
  [test-file-indices : (__tl_dyn-array i64)])
  (:cold) : i64
  (let
    [file-count : i64 (cli_svec.len paths)]
    [total-tests : i64 (array-length all-tests)]
    [file-heads : (__tl_dyn-array i64) (__tl_make-array i64 file-count)]
    [next-tests : (__tl_dyn-array i64) (__tl_make-array i64 total-tests)]
    (for [file (iterator.range 0 file-count)]
      (set! (array-ref file-heads file) -1))
    ;; Prepend in reverse collection order to preserve each file's test order.
    (for [index (iterator.range 0 total-tests)]
      (let
        [test-index : i64 (- (- total-tests 1) index)]
        [file : i64 (array-ref test-file-indices test-index)]
        (when
          (and (>= file 0) (< file file-count))
          (set! (array-ref next-tests test-index) (array-ref file-heads file))
          (set! (array-ref file-heads file) test-index))))
    (unless
      (tltest-selection-set? invocation)
      (for [file (iterator.range 0 file-count)]
        (when
          (= (array-ref file-heads file) -1)
          (let
            [source : String (cli_svec.get paths file "")]
            (when
              (and
                (io.file-exists? (string.copy (& source)))
                (tltest-source-has-inline-tests? (& source)))
              (return 1))))))
    (let
      [session : cis.InternStructuralSessionHandle
        (tltest-active-structural-session)]
      [reachable : tltest_name_map.Map
        (tltest-reachable-names session (& runtime-decls) (& all-tests))]
      (match (tltest-prune-runtime-decls-in
        session
        runtime-decls
        runtime-paths
        ""
        true
        (& reachable)
        (ast.ast-decl-list-new)
        (ast.ast-decl-path-list-new))
        [(Decls harness-decls harness-paths)
          (let
            [runner-ids : (__tl_dyn-array i64) (__tl_make-array i64 file-count)]
            [harness-path : String "<combined test harness>"]
            [pruned-key : i64
              (parser.compiler-parse-decl-list-storage-key (& harness-decls))]
            [pruned-offset : i64 harness-decls.offset]
            [pruned-count : i64 (ast.ast-decl-list-len (& harness-decls))]
            ;; Each collected test is defined in its original module.
            (for [index (iterator.range 0 total-tests)]
              (match (& (array-ref all-tests index))
                [(Case _ path module-id provenance _ body _ private-id _ _ _ _)
                  (ast.ast-decl-list-push
                    (&mut harness-decls)
                    (ast.ast-decl-module-id module-id))
                  (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                    (&mut harness-paths)
                    (string.copy path)
                    module-id
                    provenance)
                  (ast.ast-decl-list-push
                    (&mut harness-decls)
                    (ast.ast-decl-def-fn-id
                      private-id
                      (ast.ast-param-list-new)
                      (Unit)
                      body))
                  (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                    (&mut harness-paths)
                    (string.copy path)
                    module-id
                    provenance)]))
            ;; Switch to root module and import stdlib.runtime for suite helpers.
            (ast.ast-decl-list-push
              (&mut harness-decls)
              (ast.ast-decl-module-id (tltest-empty-name-id)))
            (ast.ast-decl-path-list-push-with-owner-and-provenance-id
              (&mut harness-paths)
              (string.copy (& harness-path))
              cbi.compiler-builtin-id-fix-empty
              (tltest-generated-harness-provenance-id))
            (ast.ast-decl-list-push
              (&mut harness-decls)
              (tltest-runtime-import))
            (ast.ast-decl-path-list-push-with-owner-and-provenance-id
              (&mut harness-paths)
              (string.copy (& harness-path))
              cbi.compiler-builtin-id-fix-empty
              (tltest-generated-harness-provenance-id))
            ;; Emit one runner function per file in the batch.
            (for [f (iterator.range 0 file-count)]
              (let
                [file-tests : (__tl_dyn-array InlineTest)
                  (__tl_make-array InlineTest 0)]
                [file-source : String (cli_svec.get paths f "")]
                [t : i64 (array-ref file-heads f)]
                (while (>= t 0)
                  (__tl_array-push!
                    file-tests
                    (clone-inline-test (& (array-ref all-tests t))))
                  (set! t (array-ref next-tests t)))
                (tltest-shuffle-tests! (&mut file-tests) invocation)
                (let
                  [runner-id : i64
                    (ci.intern-generated-name
                      (&
                        (str_cat.str-cat
                          "__tl_inline_file_"
                          (string.int->string f))))]
                  (set! (array-ref runner-ids f) runner-id)
                  (ast.ast-decl-list-push
                    (&mut harness-decls)
                    (ast.ast-decl-def-fn-id
                      runner-id
                      (ast.ast-param-list-new)
                      (I64)
                      (tltest-file-runner-expr (& file-tests)))))
                (set! (array-ref per-file-tests f) file-tests)
                (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                  (&mut harness-paths)
                  file-source
                  cbi.compiler-builtin-id-fix-empty
                  (tltest-generated-harness-provenance-id))))
            (ast.ast-decl-list-push
              (&mut harness-decls)
              (tltest-combined-main-decl (& runner-ids) file-count))
            (ast.ast-decl-path-list-push-with-owner-and-provenance-id
              (&mut harness-paths)
              (string.copy (& harness-path))
              cbi.compiler-builtin-id-fix-empty
              (tltest-generated-harness-provenance-id))
            (tltest-decl-list-origins-follow!
              (& harness-decls)
              pruned-key
              pruned-offset
              pruned-count)
            (let
              [base-program : ast.AstProgram
                (tltest-program-with-print-runtime
                  (& (ast.ast-program harness-decls))
                  backend-target)]
              [base-paths : ast.AstDeclPathList
                (tltest-paths-with-print-runtime backend-target harness-paths)]
              [lower-state : lower.CompilerLowerState
                (lower.compiler-lower-state-new)]
              [status : i64
                (match (tltest-add-protocol base-program base-paths cfgs)
                  [(Decls compiled-decls compiled-paths)
                    (match (tltest-lower-harness
                      lower-state
                      (string.copy first-source)
                      (ast.ast-program compiled-decls)
                      compiled-paths
                      (tltest-harness-lower-mode backend-target backend-mode)
                      (cli_svec.clone-vec effective-roots)
                      cfgs
                      (compiler_load.compiler-load-prelude-cache-key
                        "typecheck-prefix-test-cli"
                        effective-roots
                        cfgs))
                      [(Err diag)
                        (io.print-error
                          (str_cat.str-cat
                            "test: --combined diagnostic: "
                            (driver.compiler-driver-render-source-diagnostic
                              (tltest-harness-compile-diagnostic (deref diag)))
                            "\n"))
                        2]
                      [(Ok ir spans lowered-state)
                        (let
                          [hydrated-ir : ir.CompilerIrProgram
                            (tltest-hydrate-and-finish-tli-serial! ir opt-level)]
                          [link-inputs : build_run_core.SourceToolLinkInputs
                            (build_run_core.source-tool-link-inputs-with-hydrated-archives
                              (build_run_core.clone-source-tool-link-inputs
                                (& invocation.compiler.package-link-inputs)))]
                          (match (build_run_core.source-tool-link-program
                            (build_run_core.SourceToolLinkRequest
                              (string.copy first-source)
                              (Lowered hydrated-ir spans lowered-state true)
                              backend-target
                              opt-level
                              backend-mode
                              invocation.compiler.debug
                              link-inputs
                              (build_run_core.SourceToolTempFiles
                                (string.copy (& files.dir))
                                (string.copy (& files.asm))
                                (string.copy (& files.obj))
                                (string.copy (& files.bin)))
                              "test: failed to write assembly artifact"))
                            [(Ok) 0]
                            [(Err msg)
                              (io.print-error
                                (cdiag.compiler-diagnostic-tool-message
                                  (TestHarness)
                                  (str_cat.str-cat
                                    "test: --combined link error: "
                                    msg
                                    "\n")))
                              3]))])])]
              (lower.compiler-lower-state-reset! lower-state)
              (lower.compiler-lower-arena-state-release!
                (lower.compiler-lower-state-arenas lower-state))
              status))]))))

(define (tltest-combined-compile-in-entry
  [paths : (& cli_svec.Vec)]
  [roots : (& cli_svec.Vec)]
  [files : (& build_run_core.SourceToolTempFiles)]
  [per-file-tests : (&mut (__tl_dyn-array (__tl_dyn-array InlineTest)))]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [backend-target : be_state.CompilerBackendTarget]
  [invocation : (& TestInvocation)])
  (:cold) : i64
  (let
    [cwd : String (string.copy (& invocation.compiler.paths.cwd))]
    [effective-roots : cli_svec.Vec
      (tltest-combined-effective-roots paths roots)]
    [cfgs : sym_i64_env.SymI64Env (tltest-cfgs backend-target invocation)]
    [first-source : String (cli_svec.get paths 0 "")]
    [allow-prebuilt : bool (not (tltest-any-stdlib-source-path? paths))]
    [target-map : tltest_name_map.Map
      (tltest-combined-target-map paths (& cwd) (& effective-roots))]
    (match (tltest-open-stdlib-tli-for-session!
      (& first-source)
      allow-prebuilt
      (driver.compiler-driver-target-cfg-from-backend backend-target)
      (& effective-roots)
      cfgs
      opt-level
      true)
      [(Err tli-msg)
        (compiler_load.compiler-load-tli-release!)
        (io.print-error
          (cdiag.compiler-diagnostic-tool-message (ToolDiscovery) tli-msg))
        4]
      [(Ok)
        (let
          [compile-status : i64
            (match (tltest-combined-load
              paths
              (& cwd)
              (& effective-roots)
              (& target-map)
              cfgs)
              [(CombinedLoadErr message)
                (io.print-error
                  (str_cat.str-cat
                    "test: --combined load failed: "
                    message
                    "\n"))
                1]
              [(CombinedLoaded loaded-decls loaded-paths)
                (match (tltest-collect-targets
                  ""
                  (& target-map)
                  (& cwd)
                  true
                  (& loaded-decls)
                  (& loaded-paths)
                  invocation)
                  [(CombinedCollect
                      runtime-decls
                      runtime-paths
                      all-tests
                      test-file-indices)
                    (tltest-combined-compile-tests
                      paths
                      (& effective-roots)
                      files
                      per-file-tests
                      (& first-source)
                      cfgs
                      opt-level
                      backend-mode
                      backend-target
                      invocation
                      runtime-decls
                      runtime-paths
                      all-tests
                      test-file-indices)])])]
          (compiler_load.compiler-load-tli-release!)
          compile-status)])))

(define (tltest-combined-failure-label [code : i64])
  (:cold) : String
  (cond
    [(= code 1) "load failed"]
    [(= code 2) "typecheck/lower failed"]
    [(= code 3) "assemble/link failed"]
    [else "harness compile failed"]))

(define (tltest-run-combined-files
  [paths : (& cli_svec.Vec)]
  [per-file-tests : (& files (__tl_dyn-array (__tl_dyn-array InlineTest)))]
  [files : (& build_run_core.SourceToolTempFiles)]
  [target : be_state.CompilerBackendTarget]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (let
    [file-count : i64 (cli_svec.len paths)]
    [failed-files : i64 0]
    [total-tests : i64 0]
    (for [file (iterator.range 0 file-count)]
      (tltest-report-discover!
        (& (cli_svec.get paths file ""))
        (& (array-ref per-file-tests file))
        false))
    (for [file (iterator.range 0 file-count)]
      (let
        [source : String (cli_svec.get paths file "")]
        [tests : (& files (__tl_dyn-array InlineTest))
          (& (array-ref per-file-tests file))]
        [count : i64 (array-length tests)]
        (cli_option.cli-tool-write-report
          (tltest-package-source-line (& (string.copy (& source))) count))
        (+= total-tests count)
        (tltest-report-suite-begin! (& source))
        (when
          (!=
            (tltest-run-linked-file
              tests
              files
              target
              (& source)
              file
              invocation)
            0)
          (+= failed-files 1))
        (tltest-report-suite-end!
          tests
          false
          (if invocation.execution.halted
            "fail-fast"
            "not reached"))))
    (cli_option.cli-tool-write-report
      (tltest-batch-run-summary-line file-count total-tests failed-files))
    (if (= failed-files 0)
      0
      1)))

(define (tltest-run-batch-run-paths-combined
  [paths : cli_svec.Vec]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [backend-target : be_state.CompilerBackendTarget]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (let
    [count : i64 (cli_svec.len (& paths))]
    (if (<= count 1)
      (tltest-run-batch-run-paths
        paths
        target
        roots
        opt-level
        backend-mode
        backend-target
        false
        invocation)
      (match (build_run_core.source-tool-create-temp-dir
        "typelisp-test-combined")
        [(Err message)
          (io.print-error
            (cdiag.compiler-diagnostic-tool-message
              (TestHarness)
              (str_cat.str-cat "test: failed to create temp dir: " message "\n")))
          1]
        [(Ok temp-dir)
          (let
            [files : build_run_core.SourceToolTempFiles
              (build_run_core.source-tool-temp-files
                temp-dir
                "combined_harness.tl"
                backend-target)]
            [run-arena : arena.Arena (arena.make)]
            [outer-per-file-tests : (__tl_dyn-array (__tl_dyn-array InlineTest))
              (in-arena
                run-arena
                (__tl_make-array (__tl_dyn-array InlineTest) count))]
            [entry : TlTestEntry (tltest-entry-new)]
            [entry-result : i64
              (in-arena
                entry.owner
                (let
                  [per-file-tests : (__tl_dyn-array (__tl_dyn-array InlineTest))
                    (__tl_make-array (__tl_dyn-array InlineTest) count)]
                  [compiled : i64
                    (tltest-combined-compile-in-entry
                      (& paths)
                      (& roots)
                      (& files)
                      (&mut per-file-tests)
                      opt-level
                      backend-mode
                      backend-target
                      invocation)]
                  (when
                    (= compiled 0)
                    (in-arena
                      run-arena
                      (for [f (iterator.range 0 count)]
                        (let
                          [src-tests : (&
                            per-file-tests
                            (__tl_dyn-array InlineTest))
                            (& (array-ref per-file-tests f))]
                          [n : i64 (array-length src-tests)]
                          [dst-tests : (__tl_dyn-array InlineTest)
                            (__tl_make-array InlineTest 0)]
                          (for [t (iterator.range 0 n)]
                            (__tl_array-push!
                              dst-tests
                              (clone-inline-test (& (array-ref src-tests t)))))
                          (set! (array-ref outer-per-file-tests f) dst-tests)))))
                  compiled))]
            [compile-status : i64 (tltest-entry-finish entry entry-result)]
            [staged? : bool
              (and invocation.staging.active (= compile-status 0))]
            [artifact : i64
              (if staged?
                (tltest-stage-executable
                  (&mut invocation.staging)
                  (& files)
                  backend-target)
                -1)]
            (when
              staged?
              (when
                (>= artifact 0)
                (for [file (iterator.range 0 count)]
                  (let
                    [source : String (cli_svec.get (& paths) file "")]
                    (tltest-stage-add-group!
                      (&mut invocation.staging)
                      artifact
                      (& source)
                      file
                      false
                      (& (array-ref outer-per-file-tests file))))))
              (unsafe
                (arena.destroy run-arena))
              (return
                (if (>= artifact 0)
                  0
                  2)))
            (let
              [result : i64
                (if (= compile-status 0)
                  (-
                    0
                    (+
                      1
                      (tltest-run-combined-files
                        (& paths)
                        (& outer-per-file-tests)
                        (& files)
                        backend-target
                        invocation)))
                  compile-status)]
              (unsafe
                (arena.destroy run-arena))
              (let
                [cleanup : build_run_core.SourceToolCommandStatus
                  (build_run_core.source-tool-clean-temp-files files true)]
                (if (< result 0)
                  (build_run_core.source-tool-temp-cleanup-status
                    (- (- 0 result) 1)
                    cleanup)
                  (if (= result 4)
                    ;; First error wins: the combined failure stands over
                    ;; cleanup.
                    (let
                      [_cleanup cleanup]
                      1)
                    (begin
                      (io.print-error
                        (str_cat.str-cat
                          "test: --combined fallback to single-file mode ("
                          (tltest-combined-failure-label result)
                          ")\n"))
                      (build_run_core.source-tool-temp-cleanup-status
                        (tltest-run-batch-run-paths
                          paths
                          target
                          roots
                          opt-level
                          backend-mode
                          backend-target
                          false
                          invocation)
                        cleanup)))))))]))))

(define (tltest-run-batch-run
  [paths : cli_svec.Vec]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [checking? : bool]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (compiler_load.compiler-load-session-cache-enable!)
  (compiler_load.compiler-load-session-program-cache-disable!)
  (driver.compiler-driver-reset-file-state!)
  (match (build_run_core.source-tool-parse-target (string.copy (& target)))
    [(Err message)
      (io.print-error
        (cdiag.compiler-diagnostic-tool-message (ToolUsage) message))
      1]
    [(Ok backend-target)
      (when
        invocation.staging.active
        (set! invocation.staging.target backend-target)
        (set! invocation.staging.limits (tltest-stage-limits-v1 backend-target)))
      (if invocation.tool.prefix-cache-stats
        (tc_core.tc-prefix-snapshot-cache-clear!)
        unit)
      (let
        [status : i64
          (if (and (not checking?) invocation.tool.combined)
            (tltest-run-batch-run-paths-combined
              paths
              target
              roots
              opt-level
              backend-mode
              backend-target
              invocation)
            (tltest-run-batch-run-paths
              paths
              target
              roots
              opt-level
              backend-mode
              backend-target
              checking?
              invocation))]
        (if invocation.tool.prefix-cache-stats
          (tc_core.tc-prefix-snapshot-cache-print-stats
            (if checking?
              "test-check-batch"
              "test-run-batch"))
          unit)
        status)]))

(define (tltest-prepare-shuffle! [invocation : (&mut TestInvocation)])
  (:cold) : bool
  (if invocation.tool.shuffle
    (begin
      (if invocation.tool.seed-set
        unit
        (match (random.system-seed)
          [(OkSystemSeed seed)
            (set! invocation.tool.seed (cast seed : u64))
            (set! invocation.tool.seed-set true)]
          [(ErrSystemSeed error)
            (match error
              [(RandomSystemSeedUnavailable message)
                (let
                  [rendered : String (str_cat.str-cat "test: " message "\n")]
                  (io.print-error
                    (cdiag.compiler-diagnostic-tool-message
                      (TestHarness)
                      (& rendered))))])
            (return false)]))
      (cli_option.cli-tool-write-report
        (str_cat.str-cat
          "TypeLisp test shuffle seed: "
          (tltest-u64-decimal invocation.tool.seed)
          "\n"))
      (tltest-reporter-set-seed! (& (tltest-u64-decimal invocation.tool.seed)))
      true)
    true))

(define (tltest-run-config-ready
  [config : TestConfig]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (match config
    [(File source target backend-mode roots opt-level test-mode)
      (match (build_run_core.source-tool-parse-target (string.copy (& target)))
        [(Err message)
          (io.print-error
            (cdiag.compiler-diagnostic-tool-message (ToolUsage) message))
          1]
        [(Ok backend-target)
          (when
            invocation.staging.active
            (set! invocation.staging.target backend-target)
            (set!
              invocation.staging.limits
              (tltest-stage-limits-v1 backend-target))
            (let
              [entry : TlTestEntry (tltest-entry-new)]
              [status : i64
                (in-arena
                  entry.owner
                  (match (tltest-run-file-source
                    source
                    (& target)
                    (& roots)
                    opt-level
                    backend-mode
                    backend-target
                    false
                    false
                    invocation)
                    [(Ok _) (cast 0 : i64)]
                    [(Failed _) (cast 1 : i64)]
                    [(Err code) code]))]
              (return (tltest-entry-finish entry status))))
          (match (tltest-run-file-source
            source
            (& target)
            (& roots)
            opt-level
            backend-mode
            backend-target
            (or invocation.tool.list-only (tltest-check-mode? test-mode))
            false
            invocation)
            [(Ok count)
              (when
                invocation.tool.list-only
                (cli_option.cli-tool-write-report
                  (str_cat.str-cat
                    "TypeLisp tests listed: "
                    (string.int->string count)
                    " test(s)\n")))
              0]
            [(Failed _) 1]
            [(Err status) status])])]
    [(Batch paths target backend-mode roots opt-level test-mode)
      (let
        [checking? : bool
          (or invocation.tool.list-only (tltest-check-mode? test-mode))]
        (tltest-run-batch-run
          paths
          target
          roots
          (if checking?
            1
            opt-level)
          backend-mode
          checking?
          invocation))]
    [(Package manifest-path has-manifest options test-mode)
      (tltest-run-package
        manifest-path
        has-manifest
        options
        test-mode
        invocation)]))

;; Host-ISA policy for executing SIMD harnesses: the same CPUID-plus-OS-state
;; contract the SPMD gates use (`stdlib.cpu`; AVX-512 means F+BW+DQ). The
;; capabilities are parameters so the refusal is testable on every host.
(define (tltest-host-isa-refusal
  [backend-mode : be_state.CompilerBackendMode]
  [runs-avx2 : bool]
  [runs-avx512 : bool])
  (:cold) : TestMaybeString
  (match backend-mode
    [(Scalar) (No)]
    [(Sse2) (No)]
    [(Avx2)
      (if runs-avx2
        (No)
        (Some
          "test: backend mode avx2 cannot run on this host: AVX2 with OS ymm state is required; use --check, --list, or another --backend-mode"))]
    [(Avx512)
      (if runs-avx512
        (No)
        (Some
          "test: backend mode avx512 cannot run on this host: AVX-512 F, BW, and DQ with OS zmm state are required; use --check, --list, or another --backend-mode"))]))

;; `--check` and `--list` never execute a harness, so they accept every mode
;; on every host and never probe the CPU.
(define (tltest-backend-mode-executes?
  [backend-mode : be_state.CompilerBackendMode]
  [test-mode : TestMode]
  [list-only : bool])
  (:cold) : bool
  (and
    (not (be_state.compiler-backend-mode-scalar? backend-mode))
    (not list-only)
    (not (tltest-check-mode? test-mode))))

;; A run is refused once per process, before any compilation, instead of
;; trapping on the first vector instruction of some harness.
(define (tltest-host-isa-permits?
  [backend-mode : be_state.CompilerBackendMode]
  [test-mode : TestMode]
  [invocation : (& TestInvocation)])
  (:cold) : bool
  (if (tltest-backend-mode-executes?
    backend-mode
    test-mode
    invocation.tool.list-only)
    (match (tltest-host-isa-refusal
      backend-mode
      (cpu.runs-avx2?)
      (cpu.runs-avx512?))
      [(No) true]
      [(Some message)
        (io.print-error
          (cdiag.compiler-diagnostic-tool-message (ToolUsage) message))
        false])
    true))

(define (tltest-config-host-isa-permits?
  [config : (& TestConfig)]
  [invocation : (& TestInvocation)])
  (:cold) : bool
  (match config
    [(or (File _ _ backend-mode _ _ test-mode)
         (Batch _ _ backend-mode _ _ test-mode))
      (tltest-host-isa-permits? backend-mode test-mode invocation)]
    [(Package _ _ _ _) true]))

(define (tltest-staged-runnable-count [stage : (& stage TlTestStaging)]) : i64
  (let
    [runnable : i64 0]
    (for [file (iterator.range 0 (array-length stage.groups))]
      (let
        [group : (& stage TlTestStagedGroup) (& (array-ref stage.groups file))]
        (+=
          runnable
          (if group.integration
            1
            (tltest-count-runnable (& group.tests))))))
    runnable))

(defenum TlTestSuiteMode
  (SingleFile)
  (BatchFiles)
  (PackageFiles))

(define (tltest-suite-mode [config : (& TestConfig)]) : TlTestSuiteMode
  (match config
    [(File _ _ _ _ _ _) (SingleFile)]
    [(Batch _ _ _ _ _ _) (BatchFiles)]
    [(Package _ _ _ _) (PackageFiles)]))

(define (tltest-config-runs? [config : (& TestConfig)]) : bool
  (match config
    [(or (File _ _ _ _ _ mode) (Batch _ _ _ _ _ mode) (Package _ _ _ mode))
      (not (tltest-check-mode? mode))]))

(define (tltest-scheduler-ordinals
  [stage : (& stage TlTestStaging)]
  [legacy? : bool]) : (__tl_dyn-array TlTestOrdinal)
  (let
    [selected : (__tl_dyn-array TlTestOrdinal)
      (__tl_make-array TlTestOrdinal 0)]
    (for [file (iterator.range 0 (array-length stage.groups))]
      (let
        [group : (& stage TlTestStagedGroup) (& (array-ref stage.groups file))]
        (cond
          [group.integration (__tl_array-push! selected (TlTestOrdinal file 0))]
          [(not legacy?)
            (for [local (iterator.range 0 (array-length group.tests))]
              (match (& (array-ref group.tests local))
                [(Case _ _ _ _ _ _ _ _ _ (Run) _ _)
                  (__tl_array-push! selected (TlTestOrdinal file local))]
                [_ unit]))]
          [else unit])))
    selected))

(define (tltest-render-staged-group-cases
  [group : (& stage TlTestStagedGroup)]
  [suite-mode : TlTestSuiteMode]
  [queue : (&mut queue TlTestScheduler)]
  [stage : (& stage TlTestStaging)]
  [settings : (&mut TestExecutionSettings)]
  [limits : (& process.ProcessCaptureLimits)]) : i64
  (when
    group.integration
    (let
      [totals : TlTestCaseTotals (TlTestCaseTotals 0 0 0 0 0 0 0)]
      [previous-exhausted : bool queue.exhausted]
      (tltest-write-staged-report
        (string.concat3-borrowed
          "TypeLisp integration test file: "
          (& group.source)
          "\n")
        (&mut queue.write-status))
      (tltest-scheduler-render!
        queue
        stage
        group
        0
        settings
        limits
        (&mut totals))
      (when
        (and queue.exhausted (not previous-exhausted))
        (io.print-error "test: suite budget exhausted or clock unavailable\n"))
      (when
        (> totals.not-run 0)
        (io.print-error
          (string.concat3-borrowed
            "test: integration not-run: "
            (& group.source)
            "\n")))
      (return
        (if (> (+ totals.failed totals.timed-out totals.not-run) 0)
          1
          0))))
  (let
    [count : i64 (array-length group.tests)]
    [totals : TlTestCaseTotals (TlTestCaseTotals 0 0 0 0 0 0 0)]
    (match suite-mode
      [(SingleFile) unit]
      [_
        (tltest-write-staged-report
          (tltest-package-source-line (& group.source) count)
          (&mut queue.write-status))])
    (when
      (and settings.in-process (> (tltest-count-runnable (& group.tests)) 0))
      (let
        [status : i64
          (if (or settings.halted (!= queue.write-status 0))
            (tltest-summarize-not-run (& group.tests))
            (tltest-run-legacy-file
              (& group.tests)
              (& (array-ref stage.files group.artifact))
              (be_state.clone-compiler-backend-target (& stage.target))
              (& group.source)
              group.file-token
              settings
              (&mut queue.write-status)))]
        (when
          (and settings.fail-fast (!= status 0))
          (set! settings.halted true)
          (set! queue.stop-launch true))
        (return status)))
    (let
      [previous-exhausted : bool queue.exhausted]
      (for [ordinal (iterator.range 0 count)]
        (match (& (array-ref group.tests ordinal))
          [(Case _ _ _ _ _ _ _ _ _ selection _ _)
            (match selection
              [(Run)
                (tltest-scheduler-render!
                  queue
                  stage
                  group
                  ordinal
                  settings
                  limits
                  (&mut totals))]
              [_
                (tltest-report-unstarted-case!
                  (tltest-skip-case-report (& (array-ref group.tests ordinal)))
                  (&mut totals))])]))
      (when
        (and queue.exhausted (not previous-exhausted))
        (io.print-error "test: suite budget exhausted or clock unavailable\n"))
      (tltest-case-summary (& totals) count)
      (if (> (+ totals.failed totals.timed-out totals.not-run) 0)
        1
        0))))

;; One source is one report suite.
(define (tltest-render-staged-group
  [group : (& stage TlTestStagedGroup)]
  [suite-mode : TlTestSuiteMode]
  [queue : (&mut queue TlTestScheduler)]
  [stage : (& stage TlTestStaging)]
  [settings : (&mut TestExecutionSettings)]
  [limits : (& process.ProcessCaptureLimits)]) : i64
  (tltest-report-suite-begin! (& group.source))
  (let
    [status : i64
      (tltest-render-staged-group-cases
        group
        suite-mode
        queue
        stage
        settings
        limits)]
    (tltest-report-suite-end!
      (& group.tests)
      group.integration
      (if settings.halted
        "fail-fast"
        "not reached"))
    status))

(define (tltest-run-staged
  [stage : (& stage TlTestStaging)]
  [suite-mode : TlTestSuiteMode]
  [jobs : i64]
  [settings : (&mut TestExecutionSettings)]
  [write-status : (&mut i64)]) : i64
  (let
    [slot-bytes : i64
      (+
        (* 2 tltest-stream-limit)
        harness_record.channel-bytes
        harness_record.case-message-cap
        65536)]
    ;; Division checks the product before any result channel or capture exists.
    [coordinator-limit : i64 167772160]
    (when
      (or (< jobs 0) (> jobs (/ coordinator-limit slot-bytes)))
      (io.print-error "test: jobs exceed the coordinator result budget\n")
      (return 1))
    (match (process.capture-limits
      tltest-stream-limit
      tltest-stream-limit
      (process.FailAndTerminate))
      [(ErrProcessCaptureLimits error)
        (io.print-error (process.error-message error))
        1]
      [(OkProcessCaptureLimits limits)
        (let
          [queue : TlTestScheduler
            (TlTestScheduler
              (tltest-scheduler-ordinals stage settings.in-process)
              (__tl_make-array TlTestSlot jobs)
              jobs
              0
              0
              0
              false
              false
              false
              0)]
          [files : i64 (array-length stage.groups)]
          [tests : i64 0]
          [failed : i64 0]
          [integration-failed : bool false]
          [status : i64 0]
          (for [file (iterator.range 0 files)]
            (let
              [group : (& stage TlTestStagedGroup)
                (& (array-ref stage.groups file))]
              (tltest-report-discover!
                (& group.source)
                (& group.tests)
                group.integration)))
          (for [file (iterator.range 0 files)]
            (let
              [group : (& stage TlTestStagedGroup)
                (& (array-ref stage.groups file))]
              [result : i64
                (tltest-render-staged-group
                  group
                  suite-mode
                  (&mut queue)
                  stage
                  settings
                  (& limits))]
              (+=
                tests
                (if group.integration
                  1
                  (array-length group.tests)))
              (when
                (!= result 0)
                (+= failed 1)
                (when group.integration (set! integration-failed true))
                (when (> result status) (set! status result)))))
          (match suite-mode
            [(SingleFile) unit]
            [(BatchFiles)
              (tltest-write-staged-report
                (tltest-batch-run-summary-line files tests failed)
                (&mut queue.write-status))]
            [(PackageFiles)
              (unless
                integration-failed
                (tltest-write-staged-report
                  (if (= failed 0)
                    (tltest-package-summary-line (Run) files tests false)
                    (tltest-package-failed-summary-line files tests failed))
                  (&mut queue.write-status)))])
          (set! (deref write-status) queue.write-status)
          (match suite-mode
            [(SingleFile) status]
            [_
              (if (> failed 0)
                1
                0)]))])))

(define (tltest-stage-run-config
  [config : TestConfig]
  [invocation : (&mut invocation TestInvocation)]) : i64
  (let
    [suite-mode : TlTestSuiteMode (tltest-suite-mode (& config))]
    (set! invocation.staging.owner (arena.current))
    (set! invocation.staging.active true)
    (let
      [staged : i64 (tltest-run-config-ready config invocation)]
      [runnable : i64 (tltest-staged-runnable-count (& invocation.staging))]
      [workers : i64
        (if (or
          (= invocation.execution.jobs -1)
          invocation.execution.jobs-verbose)
          (thread.default-worker-count)
          1)]
      [jobs : i64
        (tltest-effective-jobs
          invocation.execution.jobs
          runnable
          workers
          invocation.staging.limits.auto-jobs)]
      [write-status : i64 0]
      [status : i64
        (cond
          [(not (= staged 0)) staged]
          [(and invocation.execution.in-process (> jobs 1))
            (io.print-error
              "test: --jobs greater than 1 requires process isolation\n")
            1]
          [else
            (when
              invocation.execution.jobs-verbose
              (let
                [limits : (& invocation TlTestStageLimits)
                  (& invocation.staging.limits)]
                (io.print-error
                  (str_cat.str-cat
                    "test: effective jobs "
                    (string.int->string jobs)
                    "; runnable "
                    (string.int->string runnable)
                    "; workers "
                    (string.int->string workers)
                    "; v1 auto ceiling "
                    (string.int->string limits.auto-jobs)
                    "; staged "
                    (string.int->string (array-length invocation.staging.files))
                    "/"
                    (string.int->string limits.executables)
                    " executables, "
                    (string.int->string invocation.staging.bytes)
                    "/"
                    (string.int->string limits.bytes)
                    " bytes\n"))))
            (tltest-run-staged
              (& invocation.staging)
              suite-mode
              jobs
              (&mut invocation.execution)
              (&mut write-status))])]
      (unless
        (tltest-stage-clean! (& invocation.staging))
        (when (= status 0) (set! status 1)))
      (cli_option.cli-tool-check-stdout write-status)
      status)))

(define (tltest-run-config
  [config : TestConfig]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (if (tltest-config-host-isa-permits? (& config) invocation)
    (if (tltest-prepare-shuffle! invocation)
      (begin
        (when
          (> invocation.execution.suite-timeout-ms 0)
          (set!
            invocation.execution.suite-start-ms
            (time.ms-or (time.monotonic-ms) -1))
          (when
            (< invocation.execution.suite-start-ms 0)
            (io.print-error "test: monotonic clock unavailable\n")
            (return 1)))
        (if (and
          (tltest-config-runs? (& config))
          (not invocation.tool.list-only))
          (tltest-stage-run-config config invocation)
          (tltest-run-config-ready config invocation)))
      1)
    1))

;; Run the `test` command over arguments starting at `start`.
(define (tltest-run-from
  [start : i64]
  [count : i64]
  [package-link-provider
    : (->
      cli_option.CompilerInvocationPaths
      String
      compiler_load.CompilerPkgManifest
      pkg_profile.PackageProfile
      be_state.CompilerBackendTarget
      ResultTlTestPackageLinkInputs)])
  (:cold) : i64
  (let
    [invocation : TestInvocation (tltest-invocation)]
    (set! invocation.compiler.package-link-provider package-link-provider)
    (match (tltest-config-from start count (&mut invocation))
      [(Ok config)
        (set! invocation.compiler.paths.debug-info invocation.compiler.debug)
        (tltest-reporter-open! (& invocation.execution))
        (tltest-reporter-finish!
          (compiler_load.compiler-command-session-finish
            (compiler_load.compiler-command-session-enter
              (& invocation.compiler.paths))
            (tltest-run-config config (&mut invocation))))]
      [(Err message)
        (io.print-error
          (cdiag.compiler-diagnostic-tool-message (ToolUsage) message))
        1]
      [(ReadError message)
        (io.print-error
          (cdiag.compiler-diagnostic-tool-message (ToolRead) message))
        1])))