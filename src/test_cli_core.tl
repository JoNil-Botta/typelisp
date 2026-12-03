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
(import compiler_owned_view as owned_view)
(import stdlib.arena)
(import stdlib.byte_buf)
(import stdlib.cpu)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.process)
(import stdlib.process_harness as harness)
(import stdlib.random)
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as tltest_name_map)
(import stdlib.vector)
(import (vector.vector String) as cli_svec)
(import cli_option_core as cli_option)
(import compiler_ir_types as ir)
(import compiler_target_cfg_core as target_cfg)
(import build_run_core)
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
(import stdlib.string)
(import stdlib.time)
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
  (Ok TestConfig)
  (Err String)
  (ReadError String))

(defenum TestMaybeString
  (No)
  (Some String))

(defenum ResultTestBatchPaths
  (Ok cli_svec.Vec)
  (Err String))

(defenum ResultTestSeed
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
  (Ok i64 i64)
  (Failed i64 i64 i64)
  (Err i64))

(defenum ResultTestFileCheck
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

(defstruct TestCompilerInputs
  (cfgs cli_svec.Vec)
  (debug bool)
  (graph-cfgs cli_svec.Vec)
  (graph-roots cli_svec.Vec)
  (graph-debug bool)
  (paths cli_option.CompilerInvocationPaths))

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
  (halted bool))

(defstruct TestInvocation
  (tool TestToolSettings)
  (compiler TestCompilerInputs)
  (execution TestExecutionSettings))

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
      paths)
    (TestExecutionSettings false false 0 0 0 false Failures false false)))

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
  (if (and invocation.tool.seed-set (not invocation.tool.shuffle))
    (Err "test: --seed requires --shuffle")
    (match batch-list
      [(Some list-path)
        (match (tltest-combined-config-error
          invocation.tool.combined
          true
          invocation.tool.list-only
          test-mode)
          [(Some message) (Err message)]
          [(No)
            (cond
              [(and
                  invocation.tool.list-only
                  invocation.tool.prefix-cache-stats)
                (Err
                  "test: --prefix-cache-stats cannot be combined with --list")]
              [has-manifest
                (Err "test: cannot combine --batch with --manifest-path")]
              [has-source (Err "test: cannot combine input paths with --batch")]
              [else
                (match (tltest-batch-paths list-path)
                  [(Err message) (ReadError message)]
                  [(Ok paths)
                    (if (cli_svec.is-empty? (& paths))
                      (Err "test: --batch list is empty")
                      (let
                        [resolved : compiler_load.ResolvedCompilerConfig
                          (compiler_load.compiler-resolve-source-config
                            (& options))]
                        [values : compiler_load.ResolvedCompilerValues
                          resolved.values]
                        (Ok
                          (Batch
                            paths
                            (cli_option.cli-option-target-name values.target)
                            (build_run_core.source-tool-backend-mode
                              values.backend-mode)
                            resolved.stdlib-bindings
                            values.opt-level
                            test-mode))))])])])]
      [(No)
        (if invocation.tool.prefix-cache-stats
          (Err "test: --prefix-cache-stats requires --batch")
          (match (tltest-combined-config-error
            invocation.tool.combined
            false
            invocation.tool.list-only
            test-mode)
            [(Some message) (Err message)]
            [(No)
              (if has-source
                (if has-manifest
                  (Err "test: cannot combine source path with --manifest-path")
                  (let
                    [resolved : compiler_load.ResolvedCompilerConfig
                      (compiler_load.compiler-resolve-source-config (& options))]
                    [values : compiler_load.ResolvedCompilerValues
                      resolved.values]
                    [source-roots : cli_svec.Vec
                      (tltest-source-roots (& source) resolved.stdlib-bindings)]
                    (Ok
                      (File
                        source
                        (cli_option.cli-option-target-name values.target)
                        (build_run_core.source-tool-backend-mode
                          values.backend-mode)
                        source-roots
                        values.opt-level
                        test-mode))))
                (Ok (Package manifest-path has-manifest options test-mode)))]))])))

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
      (cli_option.cli-args
        "test"
        (str_cat.str-cat
          "--stdlib-root <dir> --cfg <name> --target <target> --debug|-g|--backtrace --opt-level <0|1|2|s> -Os
           --check --list --filter <substring> --exact <name> --include-ignored
           --include-slow --shuffle --seed <u64> --backend-mode <mode>
           --manifest-path <file> --batch <file> --combined --prefix-cache-stats
           --isolation <mode> --timeout-ms <ms> --suite-timeout-ms <ms> --show-output <policy> --fail-fast "
          (cli_option.cli-package-profile-options)
          (tli_cli.tli-sysroot-cli-options))
        start
        count)]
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
        [(cli_option.cli-package-profile-option! (&mut options) (&mut args))
          unit]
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
        options.has-profile
        (or
          has-source
          (match (& batch-list)
            [(Some _) true]
            [_ false])))
      (return (Err (string.copy (& cli_option.cli-package-profile-mode-error)))))
    (when
      (or
        has-source
        (match (& batch-list)
          [(Some _) true]
          [(No) false]))
      (cli_option.cli-option-validate-target-cfg! (&mut args) (& options) false))
    (when
      (and
        invocation.execution.in-process
        (> invocation.execution.timeout-ms 0))
      (cli_option.cli-args-fail!
        (&mut args)
        "test: --timeout-ms requires process isolation"))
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

(define (tltest-source-line [span : ast.AstSourceSpan])
  (:cold) : i64
  (ast.ast-source-span-start-line span))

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

(define (tltest-test-selection-with
  [metadata : (& ast.AstTestMetadata)]
  [include-ignored : bool]
  [include-slow : bool])
  (:cold) : InlineTestSelection
  (match (ast.ast-test-metadata-ignore-reason metadata)
    [(Some reason)
      (if include-ignored
        (if (and (ast.ast-test-metadata-slow? metadata) (not include-slow))
          SlowSkipped
          Run)
        (Ignored reason))]
    [(No)
      (if (and (ast.ast-test-metadata-slow? metadata) (not include-slow))
        SlowSkipped
        Run)]))

(define (tltest-test-selection
  [metadata : (& ast.AstTestMetadata)]
  [invocation : (& TestInvocation)])
  (:cold) : InlineTestSelection
  (tltest-test-selection-with
    metadata
    invocation.tool.include-ignored
    invocation.tool.include-slow))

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

(define (tltest-collect-in
  [target-path : (& target-path str)]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [runtime-decls : ast.AstDeclList]
  [runtime-paths : ast.AstDeclPathList]
  [tests : (__tl_dyn-array InlineTest)]
  [invocation : (& TestInvocation)])
  (:cold) : InlineCollect
  (let
    [cur-decls : ast.AstDeclList decls]
    [cur-paths : ast.AstDeclPathList paths]
    [runtime-decls-out : ast.AstDeclList runtime-decls]
    [runtime-paths-out : ast.AstDeclPathList runtime-paths]
    [test-items : (__tl_dyn-array InlineTest) tests]
    [current-module : i64 (tltest-empty-name-id)]
    [done : bool false]
    (while (not done)
      (match (ast.ast-decl-list-step cur-decls)
        [(Nil) (set! done true)]
        [(Cons decl rest)
          (let
            [rest-decls : ast.AstDeclList rest]
            [decl-path : String
              (match (ast.ast-decl-path-list-step cur-paths)
                [(Cons path _) path]
                [(Nil) ""])]
            [decl-owner-id : i64
              (ast.ast-decl-path-list-owner-id (& cur-paths) 0 current-module)]
            [decl-prov-id : i64
              (ast.ast-decl-path-list-provenance-id
                (& cur-paths)
                0
                decl-owner-id)]
            [rest-paths : ast.AstDeclPathList
              (match (ast.ast-decl-path-list-step cur-paths)
                [(Cons _ path-rest)
                  (let
                    [path-rest : ast.AstDeclPathList path-rest]
                    path-rest)]
                [(Nil) (ast.ast-decl-path-list-new)])]
            (match (owned_view.compiler-owned-shared-view decl)
              [(Test name body-box metadata span)
                (if (and
                  (tltest-owned-test-path? target-path decl-path)
                  (tltest-test-name-selected? (ci.intern-str name) invocation))
                  (let
                    [body : i64 body-box]
                    [test-count : i64 (array-length test-items)]
                    [private-name : String (tltest-private-name test-count)]
                    [private-id : i64
                      (ci.intern-generated-name (& private-name))]
                    (__tl_array-push!
                      test-items
                      (Case
                        (ci.intern-str name)
                        decl-path
                        current-module
                        decl-prov-id
                        (tltest-source-line span)
                        body
                        private-name
                        private-id
                        (tltest-private-call-id current-module private-id)
                        (tltest-test-selection metadata invocation)
                        (ast.ast-test-metadata-timeout-ms metadata)
                        (ast.ast-test-metadata-should-fail metadata))))
                  unit)]
              [(Module name)
                (set! current-module name)
                (ast.ast-decl-list-push (&mut runtime-decls-out) decl)
                (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                  (&mut runtime-paths-out)
                  decl-path
                  decl-owner-id
                  decl-prov-id)]
              [(Import decl-meta _)
                (ast.ast-decl-list-push (&mut runtime-decls-out) decl)
                (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                  (&mut runtime-paths-out)
                  decl-path
                  decl-owner-id
                  decl-prov-id)]
              [(or (IncludeStr _ _) (IncludeStrComptime _ _)
                   (IncludeStrLzss _ _) (IncludeBin _ _))
                unit]
              [_
                (unless
                  (tltest-main-decl? (& decl))
                  (ast.ast-decl-list-push (&mut runtime-decls-out) decl)
                  (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                    (&mut runtime-paths-out)
                    decl-path
                    decl-owner-id
                    decl-prov-id))])
            (set! cur-decls rest-decls)
            (set! cur-paths rest-paths))]))
    (Collect runtime-decls-out runtime-paths-out test-items)))

(define (tltest-collect
  [source : (& source str)]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [invocation : (& TestInvocation)])
  (:cold) : InlineCollect
  (let
    [normalized : String (compiler_load.compiler-load-normalize-path source)]
    (match (tltest-collect-in
      normalized
      decls
      paths
      (ast.ast-decl-list-new)
      (ast.ast-decl-path-list-new)
      (__tl_make-array InlineTest 0)
      invocation)
      [(Collect runtime-decls runtime-paths tests)
        (tltest-shuffle-tests! (&mut tests) invocation)
        (Collect runtime-decls runtime-paths tests)])))

(define (tltest-list-line [test : InlineTest])
  (:cold) : String
  (match test
    [(Case name path _ _ line _ _ _ _ selection _ expected)
      (str_cat.str-cat
        name
        " "
        (tltest-location (& path) line)
        " "
        (match selection
          [(Run) "[run]"]
          [(SlowSkipped) "[slow-skipped]"]
          [(Ignored reason) (str_cat.str-cat "[ignored: " reason "]")])
        (if (string.eq expected "")
          "\n"
          (str_cat.str-cat " [should-fail: " expected "]\n")))]))

(define (tltest-list-tests-from [tests : (__tl_dyn-array InlineTest)])
  (:cold) : i64
  (for [index (iterator.range 0 (array-length tests))]
    (cli_option.cli-tool-write-report
      (tltest-list-line
        (owned_view.compiler-owned-array-element-shared-view tests index)))
    unit)
  (array-length tests))

(define (tltest-list-loaded
  [source : String]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [invocation : (& TestInvocation)])
  (:cold) : i64
  (match (tltest-collect source decls paths invocation)
    [(Collect _ _ tests) (tltest-list-tests-from tests)]))

(define (tltest-list-summary-line [count : i64])
  (:cold) : String
  (str_cat.str-cat
    "TypeLisp tests listed: "
    (string.int->string count)
    " test(s)\n"))

(define (tltest-print-expr [text : String])
  (:cold) : i64
  (ast.ast-expr-call
    (ast.ast-node-push (Var (tltest-print-error-id)))
    (ast.ast-expr-cons
      (ast.ast-node-push
        (Literal
          (ast.ast-lit-generated-string
            (owned_view.compiler-owned-shared-view text))))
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

(define (tltest-program-with-print-runtime
  [program : ast.AstProgram]
  [target : be_state.CompilerBackendTarget])
  (:cold) : ast.AstProgram
  (match program
    [(Program decls-box)
      (let
        [decls : ast.AstDeclList (deref decls-box)]
        (ast.ast-program
          (match target
            [(Linux)
              (ast.ast-decl-cons
                (& (tltest-print-runtime-write-decl target))
                (&
                  (ast.ast-decl-cons
                    (& (tltest-print-runtime-print-decl))
                    (& decls))))]
            [(Windows)
              (ast.ast-decl-cons
                (& (tltest-windows-get-std-handle-decl))
                (&
                  (ast.ast-decl-cons
                    (& (tltest-windows-write-file-decl))
                    (&
                      (ast.ast-decl-cons
                        (& (tltest-print-runtime-write-decl target))
                        (&
                          (ast.ast-decl-cons
                            (& (tltest-print-runtime-print-decl))
                            (& decls))))))))])))]))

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
      (match (owned_view.compiler-owned-element-view tests index)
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

(define (tltest-ignored-count [tests : (& tests (__tl_dyn-array InlineTest))])
  (:cold) : i64
  (tltest-selection-counts tests 1))

(define (tltest-slow-skipped-count
  [tests : (& tests (__tl_dyn-array InlineTest))])
  (:cold) : i64
  (tltest-selection-counts tests 2))

(define (tltest-main-exprs [tests : (& (__tl_dyn-array InlineTest))])
  (:cold) : ast.AstExprList
  (let
    [count : i64 (array-length tests)]
    [ignored : i64 (tltest-ignored-count tests)]
    [slow-skipped : i64 (tltest-slow-skipped-count tests)]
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

(define (tltest-main-decls
  [tests : (& tests (__tl_dyn-array InlineTest))]
  [executable? : bool])
  (:cold) : ast.AstDeclList
  (ast.ast-decl-cons
    (& (ast.ast-decl-module-id (tltest-empty-name-id)))
    (&
      (ast.ast-decl-cons
        (&
          (Import
            (ast.ast-decl-meta-runtime-shared-view)
            (Spec
              (Module)
              "stdlib.runtime"
              (Some cbi.compiler-builtin-id-runtime-module)
              (Some (tltest-runtime-import-alias-id))
              (box (ast.ast-decl-span-fallback)))))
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

(define (tltest-main-paths [source : String])
  (:cold) : ast.AstDeclPathList
  (ast.ast-decl-path-cons-with-owner-and-provenance-id
    (owned_view.compiler-owned-shared-view source)
    cbi.compiler-builtin-id-fix-empty
    (tltest-generated-harness-provenance-id)
    (ast.ast-decl-path-cons-with-owner-and-provenance-id
      (owned_view.compiler-owned-shared-view source)
      cbi.compiler-builtin-id-fix-empty
      (tltest-generated-harness-provenance-id)
      (ast.ast-decl-path-cons-with-owner-and-provenance-id
        source
        cbi.compiler-builtin-id-fix-empty
        (tltest-generated-harness-provenance-id)
        (ast.ast-decl-path-list-new)))))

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
    (tltest-main-paths source)))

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
      (tltest_name_map.contains? (& names) key-id)
      (and
        (not (= base-id name-id))
        (tltest_name_map.contains?
          (& names)
          (csym.compiler-symbol-name-id-key base-id)))
      (and
        (not (= leaf-id base-id))
        (tltest_name_map.contains?
          (& names)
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
  (tltest-reach-mark-expr-list-at session exprs names 0))

(define (tltest-reach-mark-expr-list-at
  [session : cis.InternStructuralSessionHandle]
  [exprs : ast.AstExprList]
  [names : tltest_name_map.Map]
  [index : i64])
  (:cold) : tltest_name_map.Map
  (if (>= index (ast.ast-expr-list-len (& exprs)))
    names
    (let
      [head : i64 (ast.ast-expr-list-get (& exprs) index 0)]
      (tltest-reach-mark-expr-list-at
        session
        exprs
        (tltest-reach-mark-expr session head names)
        (+ index 1)))))

(define (tltest-reach-mark-children
  [session : cis.InternStructuralSessionHandle]
  [node-id : i64]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (tltest-reach-mark-expr-list
    session
    (ast.ast-expr-child-ids (ast.ast-node-get node-id))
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
          (tltest-reach-mark-expr session func names)]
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
  (tltest-reach-mark-field-cleanups-at (& fields) names 0))

(define (tltest-reach-mark-field-cleanups-at
  [fields : (& fields ast.AstFieldDefList)]
  [names : tltest_name_map.Map]
  [index : i64])
  (:cold) : tltest_name_map.Map
  (if (>= index (ast.ast-field-def-list-len fields))
    names
    (match (ast.ast-field-def-list-get
      fields
      index
      (ast.ast-field-def-fallback))
      [(Def _ _ cleanup _)
        (tltest-reach-mark-field-cleanups-at
          fields
          (tltest-reach-mark-field-cleanup cleanup names)
          (+ index 1))])))

(define (tltest-reach-mark-variant-payload-cleanup
  [cleanup : ast.AstVariantPayloadCleanup]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (match cleanup
    [(Fn name)
      (tltest-reach-mark-name-id names (ci.intern-syntax-id-value name))]
    [_ names]))

(define (tltest-reach-mark-variant-payload-cleanups
  [cleanups : ast.AstVariantPayloadCleanupList]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (tltest-reach-mark-variant-payload-cleanups-at (& cleanups) names 0))

(define (tltest-reach-mark-variant-payload-cleanups-at
  [cleanups : (& cleanups ast.AstVariantPayloadCleanupList)]
  [names : tltest_name_map.Map]
  [index : i64])
  (:cold) : tltest_name_map.Map
  (if (>= index (ast.ast-variant-payload-cleanup-list-len cleanups))
    names
    (tltest-reach-mark-variant-payload-cleanups-at
      cleanups
      (tltest-reach-mark-variant-payload-cleanup
        (ast.ast-variant-payload-cleanup-list-get
          cleanups
          index
          (ast.ast-variant-payload-cleanup-fallback))
        names)
      (+ index 1))))

(define (tltest-reach-mark-variant-cleanups
  [variants : ast.AstVariantDefList]
  [names : tltest_name_map.Map])
  (:cold) : tltest_name_map.Map
  (tltest-reach-mark-variant-cleanups-at (& variants) names 0))

(define (tltest-reach-mark-variant-cleanups-at
  [variants : (& variants ast.AstVariantDefList)]
  [names : tltest_name_map.Map]
  [index : i64])
  (:cold) : tltest_name_map.Map
  (if (>= index (ast.ast-variant-def-list-len variants))
    names
    (match (ast.ast-variant-def-list-get
      variants
      index
      (ast.ast-variant-def-fallback))
      [(Def _ _ cleanups)
        (tltest-reach-mark-variant-cleanups-at
          variants
          (tltest-reach-mark-variant-payload-cleanups cleanups names)
          (+ index 1))])))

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
        (tltest-reach-mark-owner-eq-hash-hooks names))]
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
                  (ast.ast-decl-list-push (&mut result-decls) decl)
                  (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                    (&mut result-paths)
                    decl-path
                    decl-owner-id
                    decl-prov-id))
                (set! cur-decls rest)
                (set! cur-paths path-rest))])]))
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

(define (tltest-build-harness-with-session
  [session : cis.InternStructuralSessionHandle]
  [source : String]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [invocation : (& TestInvocation)]
  [executable? : bool])
  (:cold) : InlineHarness
  (match (tltest-collect source decls paths invocation)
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
                (& (tltest-generated-test-paths source (& tests))))
              count
              tests))])]))

;; Standalone tltest runs serially. Keep the active-session capture at this
;; outer adapter; every reachability predicate below it receives and validates
;; the resulting explicit capability.
(define (tltest-active-structural-session)
  (:cold) : cis.InternStructuralSessionHandle
  (cis.intern-structural-session-handle-from-source-names
    (ci.intern-source-name-session-capture-active-handle)))

(define (tltest-build-harness
  [source : String]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [invocation : (& TestInvocation)])
  (:cold) : InlineHarness
  (tltest-build-harness-with-session
    (tltest-active-structural-session)
    source
    decls
    paths
    invocation
    false))

(define (tltest-build-executable-harness
  [source : String]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [invocation : (& TestInvocation)])
  (:cold) : InlineHarness
  (tltest-build-harness-with-session
    (tltest-active-structural-session)
    source
    decls
    paths
    invocation
    true))

(define (tltest-inline-typecheck-cfgs [cfgs : sym_i64_env.SymI64Env])
  (:cold) : sym_i64_env.SymI64Env
  (cfg_core.compiler-cfg-enable cfgs "test"))

(define (tltest-inline-typecheck-program
  [decls : ast.AstDeclList]
  [tests : (__tl_dyn-array InlineTest)])
  (:cold) : ast.AstProgram
  (ast.ast-program
    (compiler_load.compiler-load-decl-list-append
      (& decls)
      (& (tltest-generated-typecheck-decls (& tests))))))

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
  (match (tltest-collect
    source
    decls
    paths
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
  (match (tltest-collect source decls paths invocation)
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
                [legacy-roots : cli_svec.Vec roots]
                (match (compiler_typecheck_api.typecheck-compiler-program-with-paths-cache
                  (tltest-inline-typecheck-program
                    pruned-decls
                    (owned_view.compiler-owned-shared-view tests))
                  (tltest-inline-typecheck-paths pruned-paths (& tests))
                  (owned_view.compiler-owned-shared-view legacy-roots)
                  cfgs
                  (compiler_typecheck_api.compiler-typecheck-prefix-cache-scope
                    cache-scope-prefix
                    legacy-roots
                    cfgs))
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
      [test-cfgs : sym_i64_env.SymI64Env (tltest-inline-typecheck-cfgs cfgs)]
      [legacy-roots : cli_svec.Vec (cli_svec.clone-vec (& roots))]
      (tltest-inline-reset-load-state!)
      (match (driver.compiler-driver-load-file-with-runtime
        (owned_view.compiler-owned-shared-view source)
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
              (tltest-diagnostic-with-source-fallback source (deref diag))))]))))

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

;; Auto-disable prebuilt stdlib when testing files inside `stdlib/` so stdlib
;; `(cfg test ...)` items and inline tests always compile from source.
(define (tltest-stdlib-source-path? [path : (& path str)])
  (:cold) : bool
  (let
    [norm : String (compiler_load.compiler-load-normalize-path path)]
    (or
      (compiler_load.compiler-load-stdlib-import? (& norm))
      (string.contains (& norm) "/stdlib/")
      (string.contains (& norm) "\\stdlib\\"))))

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
  (let
    [load-state : compiler_load.CompilerLoadSessionState
      (compiler_load.compiler-load-serial-test-session-state)]
    (compiler_dependency_tlci.compiler-dependency-tlci-prepare-deps!
      (owned_view.compiler-owned-shared-view load-state)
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
          (& load-state)
          manifest-dir
          deps
          target
          graph-cfgs
          graph-roots
          require-archive)])))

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
  [source : String]
  [roots : cli_svec.Vec]
  [manifest-dir : String]
  [package-owner : String]
  [deps : compiler_load.CompilerPkgDeps]
  [cfgs : sym_i64_env.SymI64Env]
  [graph-cfgs : sym_i64_env.SymI64Env]
  [graph-roots : (& cli_svec.Vec)]
  [cache-scope-prefix : String]
  [invocation : (& TestInvocation)])
  (:cold) : i64
  (let
    [test-cfgs : sym_i64_env.SymI64Env (tltest-inline-typecheck-cfgs cfgs)]
    [legacy-roots : cli_svec.Vec (cli_svec.clone-vec (& roots))]
    (match (tltest-package-open-tli-and-deps!
      (& source)
      (compiler_check_core.compiler-check-target-from-cfgs test-cfgs)
      (& legacy-roots)
      (& manifest-dir)
      (& deps)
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
              (owned_view.compiler-owned-shared-view source)
              (owned_view.compiler-owned-shared-view legacy-roots)
              (owned_view.compiler-owned-shared-view manifest-dir)
              (owned_view.compiler-owned-shared-view package-owner)
              deps
              true
              test-cfgs)
              [(Ok decls paths _ _)
                (tltest-inline-typecheck-loaded
                  (compiler_load.compiler-load-package-owned-path
                    (string.copy (& package-owner))
                    (& manifest-dir)
                    (& legacy-roots)
                    (string.copy (& source)))
                  (tltest-diagnostic-source source (& decls) (& paths))
                  decls
                  paths
                  roots
                  test-cfgs
                  cache-scope-prefix
                  invocation)]
              [(Err diag)
                (events.report-error
                  (driver.compiler-driver-emit-or-render-source-diagnostic
                    (tltest-diagnostic-with-source-fallback source (deref diag))))
                1])]
          (tltest-package-release-tli-and-deps!)
          status)])))

(define (tltest-inline-typecheck-package-source-scoped
  [source : String]
  [roots : cli_svec.Vec]
  [manifest-dir : String]
  [package-owner : String]
  [deps : compiler_load.CompilerPkgDeps]
  [cfg-names : cfg_core.CompilerCfgSnapshot]
  [graph-cfg-names : (& cfg_core.CompilerCfgSnapshot)]
  [graph-roots : (& cli_svec.Vec)]
  [cache-scope-prefix : String]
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
              (cfg_core.compiler-cfg-snapshot-to-env (& cfg-names))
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

(define (tltest-inline-typecheck-package-sources-from
  [sources : cli_svec.Vec]
  [index : i64]
  [roots : cli_svec.Vec]
  [manifest-dir : String]
  [package-owner : String]
  [deps : compiler_load.CompilerPkgDeps]
  [cfgs : sym_i64_env.SymI64Env]
  [graph-cfgs : sym_i64_env.SymI64Env]
  [graph-roots : (& cli_svec.Vec)]
  [cache-scope-prefix : String]
  [invocation : (& TestInvocation)])
  (:cold) : i64
  (let
    [count : i64 (cli_svec.len (& sources))]
    [cursor : i64 index]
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
                  (owned_view.compiler-owned-shared-view source)
                  (owned_view.compiler-owned-shared-view roots)
                  (owned_view.compiler-owned-shared-view manifest-dir)
                  (owned_view.compiler-owned-shared-view package-owner)
                  (owned_view.compiler-owned-shared-view deps)
                  (owned_view.compiler-owned-shared-view cfg-names)
                  (& graph-cfg-names)
                  graph-roots
                  (owned_view.compiler-owned-shared-view cache-scope-prefix)
                  invocation)))]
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
  (tltest-inline-typecheck-package-sources-from
    sources
    0
    roots
    manifest-dir
    package-owner
    deps
    cfgs
    graph-cfgs
    graph-roots
    cache-scope-prefix
    (& (tltest-invocation))))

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
    [legacy-roots : cli_svec.Vec (cli_svec.clone-vec (& roots))]
    (match (compiler_typecheck_api.typecheck-compiler-program-with-paths-cache
      (tltest-program-with-print-runtime program target)
      (tltest-paths-with-print-runtime target paths)
      (owned_view.compiler-owned-shared-view legacy-roots)
      (tltest-cfgs target invocation)
      (compiler_typecheck_api.compiler-typecheck-prefix-cache-scope
        "typecheck-prefix-test-cli"
        legacy-roots
        (tltest-cfgs target invocation)))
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

(define (tltest-report-inline-failure [source : (& str)]) : unit
  (io.print-error
    (cdiag.compiler-diagnostic-tool-message
      (TestFailure)
      (string.concat3-borrowed "test: inline test failed in " source "\n"))))

(define (tltest-report-child-status [status : i64] [stderr : String])
  (:cold) : unit
  (if (tltest-stderr-ends-with-newline? stderr)
    unit
    (io.print-error "\n"))
  (io.print-error
    (cdiag.compiler-diagnostic-tool-message
      (TestHarness)
      (str_cat.str-cat
        "typelisp test: test executable exited with exit status: "
        (string.int->string status)
        "\n"))))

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
    (owned_view.compiler-owned-shared-view bin-path)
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
    (match (process.capture-limits 1048576 1048576 (process.FailAndTerminate))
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
  [output : (& process.ProcessCapturedOutput)])
  (:cold) : unit
  (cli_option.cli-tool-check-stdout
    (events.write-bytes-guarded 1 (byte_buf.as-bytes (& output.stdout.bytes))))
  (io.stderr-write (byte_buf.as-bytes (& output.stderr.bytes))))

(define (tltest-output-limit-message
  [output : (& process.ProcessCapturedOutput)])
  (:cold) : String
  (str_cat.str-cat
    "output limit exceeded (stdout "
    (string.int->string output.stdout.observed)
    " bytes, stderr "
    (string.int->string output.stderr.observed)
    " bytes)"))

(defenum TlTestCaseResult
  (Passed)
  (Expected)
  (Failed)
  (Timeout))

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

(define (tltest-case-expects-failure? [test : (& InlineTest)])
  (:cold) : bool
  (match test
    [(Case _ _ _ _ _ _ _ _ _ _ _ expected) (not (string.eq expected ""))]))

(define (tltest-report-completed-case
  [test : (& InlineTest)]
  [status : i64]
  [message : (& str)]
  [exceeded? : bool])
  (:cold) : TlTestCaseResult
  (let
    [expected? : bool (tltest-case-expects-failure? test)]
    (cond
      [exceeded?
        (tltest-print-case-failure
          test
          "assertion diagnostic output limit exceeded")
        (Failed)]
      [(!= (= status 1) expected?)
        (tltest-print-case-failure
          test
          (if expected?
            "unexpected pass"
            ""))
        (io.stderr-write (byte_buf.str-as-bytes message))
        (match test
          [(Case _ path _ _ _ _ _ _ _ _ _ _)
            (tltest-report-inline-failure path)])
        (Failed)]
      [expected?
        (match test
          [(Case name _ _ _ _ _ _ _ _ _ _ _)
            (io.print-error
              (str_cat.str-cat "expected failure " (string.copy name) "\n"))])
        (io.stderr-write (byte_buf.str-as-bytes message))
        (Expected)]
      [else
        (io.print-error (tltest-ok-line test))
        (Passed)])))

(define (tltest-run-selected-case
  [test : (& InlineTest)]
  [files : (& build_run_core.SourceToolTempFiles)]
  [target : be_state.CompilerBackendTarget]
  [source : (& str)]
  [file : i64]
  [ordinal : i64]
  [milliseconds : i64]
  [settings : (& TestExecutionSettings)])
  (:cold) : TlTestCaseResult
  (tltest-report-case-start test)
  (match (tltest-run-harness-child
    (tltest-run-command files target source)
    file
    ordinal
    0
    false
    milliseconds)
    [(Exited output completion)
      (let
        [status : i64 output.status]
        (match completion
          [(Complete message exceeded?)
            (when
              (tltest-show-case-output?
                settings
                (or
                  exceeded?
                  (!= (= status 1) (tltest-case-expects-failure? test))))
              (tltest-forward-case-streams (& output)))
            (tltest-report-completed-case test status (& message) exceeded?)]
          [_
            (when
              (tltest-show-case-output? settings true)
              (tltest-forward-case-streams (& output)))
            (tltest-print-case-failure
              test
              (str_cat.str-cat
                "missing or invalid completion (exit "
                (string.int->string status)
                ")"))
            (tltest-report-child-status status "")
            (Failed)]))]
    [(TimedOut output _)
      (when
        (tltest-show-case-output? settings true)
        (tltest-forward-case-streams (& output)))
      (tltest-print-case-failure
        test
        (str_cat.str-cat
          "timed out after "
          (string.int->string milliseconds)
          " ms"))
      (Timeout)]
    [(OutputLimited output _)
      (when
        (tltest-show-case-output? settings true)
        (tltest-forward-case-streams (& output)))
      (tltest-print-case-failure test (tltest-output-limit-message (& output)))
      (Failed)]
    [(InfrastructureFailed message)
      (tltest-print-case-failure test message)
      (Failed)]))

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
  [result : TlTestCaseResult])
  (:cold) : unit
  (match result
    [(Passed) (+= totals.passed 1)]
    [(Expected) (+= totals.expected 1)]
    [(Failed) (+= totals.failed 1)]
    [(Timeout) (+= totals.timed-out 1)]))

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
    (match (tltest-run-selected-case
      test
      files
      target
      source
      file
      ordinal
      milliseconds
      settings)
      [(Passed) (+= totals.passed 1)]
      [(Expected) (+= totals.expected 1)]
      [(Failed) (+= totals.failed 1)]
      [(Timeout) (+= totals.timed-out 1)])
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
              [(Ignored _) (+= totals.ignored 1)]
              [(SlowSkipped) (+= totals.slow-skipped 1)]
              [(Run)
                (let
                  [remaining : i64 (tltest-suite-remaining settings)]
                  (cond
                    [(<= remaining 0)
                      (set! budget-exhausted? true)
                      (+= totals.not-run 1)]
                    [(and
                        settings.fail-fast
                        (> (+ totals.failed totals.timed-out) 0))
                      (+= totals.not-run 1)]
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
                        (&mut totals))]))])])))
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
  [timed-out? : bool])
  (:cold) : i64
  (let
    [count : i64 (array-length tests)]
    [totals : TlTestCaseTotals (TlTestCaseTotals 0 0 0 0 0 0 0)]
    (for [ordinal (iterator.range 0 count)]
      (let
        [test : (& tests InlineTest) (& (array-ref tests ordinal))]
        (match test
          [(Case _ _ _ _ _ _ _ _ _ selection _ _)
            (match selection
              [(Ignored _) (+= totals.ignored 1)]
              [(SlowSkipped) (+= totals.slow-skipped 1)]
              [(Run)
                (cond
                  [(= ordinal active)
                    (tltest-report-case-start test)
                    (tltest-print-case-failure test (string.copy termination))
                    (if timed-out?
                      (+= totals.timed-out 1)
                      (+= totals.failed 1))]
                  [(and
                      (< ordinal (array-length cases))
                      (> (array-ref cases ordinal).status 0))
                    (let
                      [result : (& cases harness.LegacyCaseResult)
                        (& (array-ref cases ordinal))]
                      (tltest-report-case-start test)
                      (tltest-count-case!
                        (&mut totals)
                        (tltest-report-completed-case
                          test
                          (- result.status 1)
                          (& result.message)
                          result.message-overflow)))]
                  [else (+= totals.not-run 1)])])])))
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
  [timed-out? : bool])
  (:cold) : i64
  (match completion
    [(LegacyComplete results)
      (tltest-report-legacy-cases tests (& results) -1 termination timed-out?)]
    [(LegacyIncomplete active results)
      (tltest-report-legacy-cases
        tests
        (& results)
        active
        termination
        timed-out?)]
    [_
      (tltest-report-legacy-cases
        tests
        (& (__tl_make-array harness.LegacyCaseResult 0))
        -1
        termination
        timed-out?)]))

(define (tltest-run-legacy-file
  [tests : (& tests (__tl_dyn-array InlineTest))]
  [files : (& build_run_core.SourceToolTempFiles)]
  [target : be_state.CompilerBackendTarget]
  [source : (& str)]
  [file : i64]
  [settings : (& TestExecutionSettings)])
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
          false)))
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
            (tltest-forward-case-streams (& output)))
          (if completed?
            (tltest-finish-legacy-file tests completion "" false)
            (let
              [message : String
                (str_cat.str-cat
                  "missing or invalid completion (exit "
                  (string.int->string status)
                  ")")]
              (tltest-finish-legacy-file tests completion (& message) false)
              (tltest-report-child-status status "")
              2)))]
      [(TimedOut output completion)
        (when
          (tltest-show-case-output? settings true)
          (tltest-forward-case-streams (& output)))
        (tltest-finish-legacy-file
          tests
          completion
          "in-process suite timed out"
          true)]
      [(OutputLimited output completion)
        (when
          (tltest-show-case-output? settings true)
          (tltest-forward-case-streams (& output)))
        (let
          [message : String (tltest-output-limit-message (& output))]
          (tltest-finish-legacy-file tests completion (& message) false))]
      [(InfrastructureFailed message)
        (tltest-finish-legacy-file tests (Missing) (& message) false)
        2])))

(define (tltest-summarize-not-run [tests : (& (__tl_dyn-array InlineTest))])
  (:cold) : i64
  (let
    [count : i64 (array-length tests)]
    [ignored : i64 (tltest-ignored-count tests)]
    [slow-skipped : i64 (tltest-slow-skipped-count tests)]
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
      [status : i64
        (if invocation.execution.in-process
          (tltest-run-legacy-file
            tests
            files
            target
            source
            file
            (& invocation.execution))
          (tltest-run-selected-file
            tests
            files
            target
            source
            file
            (& invocation.execution)))]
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

(define (tltest-run-harness-in-temp-with-lower-state
  [lower-state : lower.CompilerLowerState]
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
    [files : build_run_core.SourceToolTempFiles
      (build_run_core.source-tool-temp-files temp-dir source target)]
    [legacy-roots : cli_svec.Vec (cli_svec.clone-vec (& roots))]
    ;; Generated inline harnesses reserve status 1 for recoverable assertion
    ;; failures, so a harness that cannot be built, cannot start, or aborts or
    ;; traps maps to status 2. Integration programs keep their historical 0/1
    ;; normalization.
    [failed : i64
      (if inline-harness
        2
        1)]
    (match (lower.lower-compiler-program-with-decl-paths-mode-cache-and-state
      lower-state
      (string.copy (& entry-path))
      program
      paths
      (tltest-harness-lower-mode target backend-mode)
      (owned_view.compiler-owned-shared-view legacy-roots)
      (tltest-cfgs target invocation)
      (compiler_typecheck_api.compiler-typecheck-prefix-cache-scope
        "typecheck-prefix-test-cli"
        legacy-roots
        (tltest-cfgs target invocation)))
      [(Ok ir spans lower-state)
        (let
          [hydrated-ir : ir.CompilerIrProgram
            (tltest-hydrate-and-finish-tli-serial! ir opt-level)]
          [link-inputs : build_run_core.SourceToolLinkInputs
            (build_run_core.source-tool-link-inputs-with-hydrated-archives
              (build_run_core.source-tool-link-inputs-empty))]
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
              (build_run_core.source-tool-clean-temp-files files true)
              failed]
            [(Ok)
              (driver.compiler-driver-reset-analysis-state!)
              (if inline-harness
                (let
                  [status : i64
                    (tltest-run-linked-file
                      tests
                      (& files)
                      target
                      (& source)
                      0
                      invocation)]
                  (build_run_core.source-tool-clean-temp-files files true)
                  status)
                (match (process.output
                  (tltest-run-command (& files) target (& source)))
                  [(OkProcessOutput output)
                    (build_run_core.source-tool-forward-output output)
                    (build_run_core.source-tool-clean-temp-files files true)
                    (if (process.success? (& output))
                      0
                      (begin
                        (tltest-report-child-status
                          (process.output-status (& output))
                          (process.output-stderr (& output)))
                        1))]
                  [(ErrProcessOutput error)
                    (io.print-error
                      (cdiag.compiler-diagnostic-tool-message
                        (TestHarness)
                        (tltest-run-executable-error-message
                          files.bin
                          files.dir
                          error)))
                    failed]))]))]
      [(Err diag)
        (compiler_load.compiler-load-tli-release!)
        (io.print-error
          (tltest-render-source-diagnostic
            (if (string.eq entry-path "")
              (string.copy (& source))
              entry-path)
            diagnostic-source
            (tltest-harness-compile-diagnostic (deref diag))))
        (build_run_core.source-tool-clean-temp-files files true)
        failed])))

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
    [status : i64
      (tltest-run-harness-in-temp-with-lower-state
        lower-state
        source
        entry-path
        diagnostic-source
        program
        paths
        roots
        target
        opt-level
        backend-mode
        inline-harness
        tests
        temp-dir
        invocation)]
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
    (and inline-harness invocation.execution.halted)
    (return (tltest-summarize-not-run tests)))
  (match (build_run_core.source-tool-parse-target
    (owned_view.compiler-owned-shared-view target))
    [(Err message)
      (io.print-error
        (cdiag.compiler-diagnostic-tool-message (ToolUsage) message))
      1]
    [(Ok backend-target)
      (match (build_run_core.source-tool-create-temp-dir "typelisp-test")
        [(Ok temp-dir)
          (let
            [with-runtime : ast.AstProgram
              (tltest-program-with-print-runtime program backend-target)]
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
    (owned_view.compiler-owned-shared-view source)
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
    [legacy-roots : cli_svec.Vec (cli_svec.clone-vec (& roots))]
    (match (compiler_typecheck_api.typecheck-compiler-program-with-paths-cache
      (ast.ast-program decls)
      paths
      (owned_view.compiler-owned-shared-view legacy-roots)
      (tltest-cfgs target invocation)
      (compiler_typecheck_api.compiler-typecheck-prefix-cache-scope
        "typecheck-prefix-test-cli"
        legacy-roots
        (tltest-cfgs target invocation)))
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

(define (tltest-no-tests-run
  [source : String]
  [target : String]
  [program : ast.AstProgram]
  [paths : ast.AstDeclPathList]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  ;; `test --check` owns source typechecking. Run the zero-test harness built
  ;; from the pruned runtime declarations so backend-emitted allocator calls
  ;; still have their exported abort handlers; the harness replaces the source
  ;; `main` with the generated zero-test runner.
  (tltest-run-direct
    source
    program
    paths
    roots
    target
    opt-level
    backend-mode
    (& (__tl_make-array InlineTest 0))
    invocation))

(define (tltest-source-prefix-space? [c : char]) : bool
  (or (= c ' ') (= c '\t')))

(define (tltest-source-line-break? [c : char]) : bool
  (or (= c '\n') (= c '\r')))

(define (tltest-inline-marker-boundary?
  [source : (& source str)]
  [idx : i64]
  [n : i64]) : bool
  (if (>= idx n)
    true
    (let
      [c : char (string.string-ref source idx)]
      (or
        (tltest-source-prefix-space? c)
        (tltest-source-line-break? c)
        (= c ')')))))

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
          [(and open (tltest-source-line-break? c))
            (+= i 1)
            (set! open true)]
          [(and open (tltest-source-prefix-space? c))
            (+= i 1)
            (set! open true)]
          [(and open (tltest-inline-marker-at? source i n)) (set! found true)]
          [(tltest-source-line-break? c)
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

(define (tltest-package-tests-prefix [manifest-dir : String])
  (:cold) : String
  (str_cat.str-cat
    (compiler_load.compiler-load-normalize-path
      (package_source_core.package-source-root-join manifest-dir "tests"))
    "/"))

(define (tltest-package-test-source?
  [source : (& source str)]
  [tests-prefix : (& tests-prefix str)])
  (:cold) : bool
  (source_text.starts-with?
    (compiler_load.compiler-load-normalize-path source)
    tests-prefix))

(define (tltest-package-tests-subdir-prefix
  [tests-prefix : String]
  [name : String])
  (:cold) : String
  (str_cat.str-cat tests-prefix name "/"))

(define (tltest-package-manifest-managed-integration? [tests-prefix : String])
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
  [source : String]
  [tests-prefix : String]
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
            (string.copy (& tests-prefix))
            (string.copy dir)))))))

(define (tltest-package-integration-source?
  [source : String]
  [tests-prefix : String])
  (:cold) : bool
  (let
    [manifest-managed : bool
      (tltest-package-manifest-managed-integration?
        (string.copy (& tests-prefix)))]
    (not
      (tltest-package-reserved-fixture-source?
        source
        tests-prefix
        manifest-managed))))

(define (tltest-decls-have-main? [decls : ast.AstDeclList])
  (:cold) : bool
  (match (ast.ast-decl-list-step decls)
    [(Nil) false]
    [(Cons decl rest)
      (if (tltest-main-decl? (& decl))
        true
        (tltest-decls-have-main? rest))]))

(define (tltest-package-source-line [source : String] [count : i64])
  (:cold) : String
  (str_cat.str-cat
    "TypeLisp test file: "
    source
    " ("
    (string.int->string count)
    " test(s))\n"))

(define (tltest-package-summary-line
  [mode : TestMode]
  [file-count : i64]
  [test-count : i64]
  [invocation : (& TestInvocation)])
  (:cold) : String
  (if invocation.tool.list-only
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
  (match (tltest-build-harness-with-session
    (tltest-active-structural-session)
    (owned_view.compiler-owned-shared-view source)
    (owned_view.compiler-owned-shared-view decls)
    (owned_view.compiler-owned-shared-view paths)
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
            (cli_option.cli-tool-write-report
              (tltest-package-source-line
                (owned_view.compiler-owned-shared-view source)
                count))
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

(define (tltest-package-integration-line [source : String])
  (:cold) : String
  (str_cat.str-cat "TypeLisp integration test file: " source "\n"))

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
  [tests-prefix : String]
  [invocation : (& TestInvocation)])
  (:cold) : cli_svec.Vec
  (let
    [selected : cli_svec.Vec (cli_svec.new)]
    (for [index (iterator.range 0 (cli_svec.len (& sources)))]
      (let
        [source : String (cli_svec.get (& sources) index "")]
        (if (and
          (tltest-package-integration-source?
            (owned_view.compiler-owned-shared-view source)
            (owned_view.compiler-owned-shared-view tests-prefix))
          (tltest-package-integration-selected? source invocation))
          (cli_svec.push-ref! (&mut selected) source)
          unit)))
    (tltest-shuffle-string-vec! (&mut selected) invocation)
    selected))

(define (tltest-package-integration-missing-main [source : String])
  (:cold) : String
  (str_cat.str-cat "test: integration test file has no main: " source "\n"))

(define (tltest-package-integration-check
  [source : String]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [roots : cli_svec.Vec]
  [target : be_state.CompilerBackendTarget]
  [invocation : (& TestInvocation)])
  (:cold) : ResultTestPackageTotals
  (cli_option.cli-tool-write-report
    (tltest-package-integration-line
      (owned_view.compiler-owned-shared-view source)))
  (if (tltest-decls-have-main? (owned_view.compiler-owned-shared-view decls))
    (let
      [diagnostic-source : TlTestDiagnosticSource
        (tltest-diagnostic-source (string.copy (& source)) (& decls) (& paths))]
      [legacy-roots : cli_svec.Vec (cli_svec.clone-vec (& roots))]
      (match (compiler_typecheck_api.typecheck-compiler-program-with-paths-cache
        (ast.ast-program decls)
        paths
        (owned_view.compiler-owned-shared-view legacy-roots)
        (tltest-cfgs target invocation)
        (compiler_typecheck_api.compiler-typecheck-prefix-cache-scope
          "typecheck-prefix-test-cli"
          legacy-roots
          (tltest-cfgs target invocation)))
        [(ResultCompilerTypecheck.Ok _) (Ok 1 1)]
        [(ResultCompilerTypecheck.Err diag)
          (io.print-error
            (tltest-render-source-diagnostic
              source
              diagnostic-source
              (cdiag.compiler-diagnostic-list-first (deref diag))))
          (Err 1)]))
    (begin
      (io.print-error
        (cdiag.compiler-diagnostic-tool-message
          (TestHarness)
          (tltest-package-integration-missing-main source)))
      (Err 1))))

(define (tltest-package-integration-run
  [source : String]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [invocation : (&mut TestInvocation)])
  (:cold) : ResultTestPackageTotals
  (cli_option.cli-tool-write-report
    (tltest-package-integration-line
      (owned_view.compiler-owned-shared-view source)))
  (if (tltest-decls-have-main? (owned_view.compiler-owned-shared-view decls))
    (let
      [status : i64
        (tltest-run-direct-with-entry
          (string.copy (& source))
          ""
          (tltest-diagnostic-source source (& decls) (& paths))
          (ast.ast-program decls)
          paths
          roots
          target
          opt-level
          backend-mode
          false
          (& (__tl_make-array InlineTest 0))
          invocation)]
      (if (= status 0)
        (Ok 1 1)
        (Err status)))
    (begin
      (io.print-error
        (cdiag.compiler-diagnostic-tool-message
          (TestHarness)
          (tltest-package-integration-missing-main source)))
      (Err 1))))

(define (tltest-package-run-integration-source
  [source : String]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [test-mode : TestMode]
  [backend-target : be_state.CompilerBackendTarget]
  [manifest-dir : String]
  [package-owner : String]
  [deps : compiler_load.CompilerPkgDeps]
  [invocation : (&mut TestInvocation)])
  (:cold) : ResultTestPackageTotals
  (if (tltest-package-integration-selected? source invocation)
    (if invocation.tool.list-only
      (begin
        (cli_option.cli-tool-write-report (str_cat.str-cat source "\n"))
        (Ok 1 1))
      (let
        [cfgs : sym_i64_env.SymI64Env (tltest-cfgs backend-target invocation)]
        [target-cfg : target_cfg.CompilerTargetCfg
          (compiler_check_core.compiler-check-target-from-cfgs cfgs)]
        (match (tltest-package-open-tli-and-deps!
          (& source)
          target-cfg
          (& roots)
          (& manifest-dir)
          (& deps)
          cfgs
          (tltest-graph-cfgs target-cfg invocation)
          (& invocation.compiler.graph-roots)
          opt-level
          (not (tltest-check-mode? test-mode)))
          [(Err diag)
            (tltest-package-release-tli-and-deps!)
            (io.print-error
              (compiler_load.compiler-load-render-package-diagnostic
                (deref diag)))
            (Err 1)]
          [(Ok)
            (let
              [result : ResultTestPackageTotals
                (match (driver.compiler-driver-load-package-file-with-runtime-owned-cfg
                  (owned_view.compiler-owned-shared-view source)
                  (owned_view.compiler-owned-shared-view roots)
                  manifest-dir
                  package-owner
                  deps
                  true
                  cfgs)
                  [(Ok decls paths _ _)
                    (match test-mode
                      [(Check)
                        (tltest-package-integration-check
                          source
                          decls
                          paths
                          roots
                          backend-target
                          invocation)]
                      [(Run)
                        (tltest-package-integration-run
                          source
                          target
                          roots
                          opt-level
                          backend-mode
                          decls
                          paths
                          invocation)])]
                  [(Err diag)
                    (io.print-error
                      (str_cat.str-cat
                        "test: integration test source failed: "
                        source))
                    (io.print-error
                      (driver.compiler-driver-render-source-diagnostic
                        (deref diag)))
                    (Err 1)])]
              (tltest-package-release-tli-and-deps!)
              result)])))
    (Ok 0 0)))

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
    [parent-default : compiler_load.CompilerLoadSessionState
      (compiler_load.compiler-load-global-array-element-shared-view
        compiler_load.compiler-load-default-session-state
        0)]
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
    (compiler_load.compiler-load-default-session-state-set!
      (owned_view.compiler-owned-shared-view entry-load))
    (compiler_load.compiler-load-session-state-use! entry-load)
    (compiler_load.compiler-load-session-set-package-profile!
      (compiler_load.compiler-load-serial-test-session-state)
      profile)
    (compiler_load.compiler-load-session-cache-enable!)
    (compiler_load.compiler-load-session-program-cache-disable!)
    (tc_core.tc-serial-job-state-set!
      (owned_view.compiler-owned-shared-view entry-job))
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
      (compiler_load.compiler-load-session-state-dotted-path-cache-reset!
        (compiler_load.compiler-load-serial-test-session-state))
      (compiler_load.compiler-load-session-fresh-reset!)
      (tc_core.tc-job-state-retire-owned-storage! (tc_core.tc-serial-job-state))
      (driver.compiler-driver-state-destroy-uncommitted-pools! pools)))
  (tc_core.tc-serial-job-state-set! entry.parent-job)
  (compiler_load.compiler-load-default-session-state-set! entry.parent-default)
  (if (array-ref entry.parent-load.intern-state-ready 0)
    (compiler_load.compiler-load-session-state-use-with-intern-state!
      entry.parent-load
      (owned_view.compiler-owned-array-element-shared-view
        entry.parent-load.intern-state
        0))
    (compiler_load.compiler-load-session-state-use! entry.parent-load))
  (unsafe
    (arena.destroy entry.owner))
  (driver.compiler-driver-clear-last-hydrated-archive-path!)
  result)

(define (tltest-package-run-integration-source-isolated-count
  [source : String]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [test-mode : TestMode]
  [backend-target : be_state.CompilerBackendTarget]
  [manifest-dir : String]
  [package-owner : String]
  [deps : compiler_load.CompilerPkgDeps]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (let
    [entry : TlTestEntry (tltest-entry-new)]
    [entry-result : i64
      (in-arena
        entry.owner
        (driver.compiler-driver-reset-file-state!)
        (match (tltest-package-run-integration-source
          source
          target
          roots
          opt-level
          backend-mode
          test-mode
          backend-target
          manifest-dir
          package-owner
          deps
          invocation)
          [(Err status) (- 0 status)]
          [(Failed _ tests _) (- 0 (+ tltest-failed-count-offset tests))]
          [(Ok _ tests) tests]))]
    (tltest-entry-finish entry entry-result)))

(define (tltest-package-run-source
  [source : String]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [test-mode : TestMode]
  [backend-target : be_state.CompilerBackendTarget]
  [manifest-dir : String]
  [package-owner : String]
  [deps : compiler_load.CompilerPkgDeps]
  [invocation : (&mut TestInvocation)])
  (:cold) : ResultTestPackageTotals
  (if (tltest-source-has-inline-tests? (& source))
    (let
      [source-roots : cli_svec.Vec (tltest-source-roots (& source) roots)]
      [legacy-roots : cli_svec.Vec (cli_svec.clone-vec (& source-roots))]
      [cfgs : sym_i64_env.SymI64Env (tltest-cfgs backend-target invocation)]
      [target-cfg : target_cfg.CompilerTargetCfg
        (compiler_check_core.compiler-check-target-from-cfgs cfgs)]
      (match (tltest-package-open-tli-and-deps!
        (& source)
        target-cfg
        (& legacy-roots)
        (& manifest-dir)
        (& deps)
        cfgs
        (tltest-graph-cfgs target-cfg invocation)
        (& invocation.compiler.graph-roots)
        opt-level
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
                (owned_view.compiler-owned-shared-view source)
                (owned_view.compiler-owned-shared-view legacy-roots)
                (owned_view.compiler-owned-shared-view manifest-dir)
                (owned_view.compiler-owned-shared-view package-owner)
                deps
                true
                cfgs)
                [(Ok decls paths _ _)
                  (let
                    [owned-source : String
                      (compiler_load.compiler-load-package-owned-path
                        (string.copy (& package-owner))
                        (& manifest-dir)
                        (& legacy-roots)
                        (string.copy (& source)))]
                    (tltest-package-run-one
                      owned-source
                      (tltest-diagnostic-source source (& decls) (& paths))
                      target
                      source-roots
                      opt-level
                      backend-mode
                      test-mode
                      backend-target
                      decls
                      paths
                      invocation))]
                [(Err diag)
                  (io.print-error
                    (str_cat.str-cat "test: package source failed: " source))
                  (io.print-error
                    (driver.compiler-driver-render-source-diagnostic
                      (deref diag)))
                  (Err 1)])]
            (tltest-package-release-tli-and-deps!)
            result)]))
    (Ok 0 0)))

(define (tltest-package-run-source-isolated-count
  [source : String]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [test-mode : TestMode]
  [backend-target : be_state.CompilerBackendTarget]
  [manifest-dir : String]
  [package-owner : String]
  [deps : compiler_load.CompilerPkgDeps]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (let
    [entry : TlTestEntry (tltest-entry-new)]
    [entry-result : i64
      (in-arena
        entry.owner
        (driver.compiler-driver-reset-file-state!)
        (match (tltest-package-run-source
          source
          target
          roots
          opt-level
          backend-mode
          test-mode
          backend-target
          manifest-dir
          package-owner
          deps
          invocation)
          [(Err status) (- 0 status)]
          [(Failed _ tests _) (- 0 (+ tltest-failed-count-offset tests))]
          [(Ok _ tests) tests]))]
    (tltest-entry-finish entry entry-result)))

(define (tltest-package-run-sources-from
  [sources : cli_svec.Vec]
  [tests-prefix : (& tests-prefix str)]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [test-mode : TestMode]
  [backend-target : be_state.CompilerBackendTarget]
  [manifest-dir : String]
  [package-owner : String]
  [deps : compiler_load.CompilerPkgDeps]
  [file-count : i64]
  [test-count : i64]
  [failed-file-count : i64]
  [invocation : (&mut TestInvocation)])
  (:cold) : ResultTestPackageTotals
  (for [index (iterator.range 0 (cli_svec.len (& sources)))]
    (let
      [source : String (cli_svec.get (& sources) index "")]
      (if (tltest-package-test-source? source tests-prefix)
        unit
        (let
          [source-tests : i64
            (tltest-package-run-source-isolated-count
              source
              (owned_view.compiler-owned-shared-view target)
              (owned_view.compiler-owned-shared-view roots)
              opt-level
              backend-mode
              test-mode
              backend-target
              (owned_view.compiler-owned-shared-view manifest-dir)
              (owned_view.compiler-owned-shared-view package-owner)
              (owned_view.compiler-owned-shared-view deps)
              invocation)]
          (if (<= source-tests (- 0 tltest-failed-count-offset))
            (let
              [failed-tests : i64
                (- (- 0 source-tests) tltest-failed-count-offset)]
              (set! file-count (+ file-count 1))
              (set! test-count (+ test-count failed-tests))
              (set! failed-file-count (+ failed-file-count 1)))
            (if (< source-tests 0)
              (return (Err (- 0 source-tests)))
              (begin
                (set!
                  file-count
                  (if (= source-tests 0)
                    file-count
                    (+ file-count 1)))
                (set! test-count (+ test-count source-tests)))))))))
  (if (= failed-file-count 0)
    (Ok file-count test-count)
    (Failed file-count test-count failed-file-count)))

(define (tltest-package-run-sources
  [sources : cli_svec.Vec]
  [tests-prefix : (& tests-prefix str)]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [test-mode : TestMode]
  [backend-target : be_state.CompilerBackendTarget]
  [manifest-dir : String]
  [package-owner : String]
  [deps : compiler_load.CompilerPkgDeps]
  [file-count : i64]
  [test-count : i64]
  [invocation : (&mut TestInvocation)])
  (:cold) : ResultTestPackageTotals
  (tltest-package-run-sources-from
    sources
    tests-prefix
    target
    roots
    opt-level
    backend-mode
    test-mode
    backend-target
    manifest-dir
    package-owner
    deps
    file-count
    test-count
    0
    invocation))

(define (tltest-package-run-integration-sources-from
  [sources : cli_svec.Vec]
  [tests-prefix : String]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [test-mode : TestMode]
  [backend-target : be_state.CompilerBackendTarget]
  [manifest-dir : String]
  [package-owner : String]
  [deps : compiler_load.CompilerPkgDeps]
  [file-count : i64]
  [test-count : i64]
  [failed-file-count : i64]
  [invocation : (&mut TestInvocation)])
  (:cold) : ResultTestPackageTotals
  (for [index (iterator.range 0 (cli_svec.len (& sources)))]
    (let
      [source : String (cli_svec.get (& sources) index "")]
      (if (tltest-package-integration-source?
        (owned_view.compiler-owned-shared-view source)
        (owned_view.compiler-owned-shared-view tests-prefix))
        (let
          [source-tests : i64
            (tltest-package-run-integration-source-isolated-count
              source
              (owned_view.compiler-owned-shared-view target)
              (owned_view.compiler-owned-shared-view roots)
              opt-level
              backend-mode
              test-mode
              backend-target
              (owned_view.compiler-owned-shared-view manifest-dir)
              (owned_view.compiler-owned-shared-view package-owner)
              (owned_view.compiler-owned-shared-view deps)
              invocation)]
          (if (<= source-tests (- 0 tltest-failed-count-offset))
            (let
              [failed-tests : i64
                (- (- 0 source-tests) tltest-failed-count-offset)]
              (set! file-count (+ file-count 1))
              (set! test-count (+ test-count failed-tests))
              (set! failed-file-count (+ failed-file-count 1)))
            (if (< source-tests 0)
              (return (Err (- 0 source-tests)))
              (begin
                (set!
                  file-count
                  (if (= source-tests 0)
                    file-count
                    (+ file-count 1)))
                (set! test-count (+ test-count source-tests))))))
        unit)))
  (if (= failed-file-count 0)
    (Ok file-count test-count)
    (Failed file-count test-count failed-file-count)))

(define (tltest-package-run-integration-sources
  [sources : cli_svec.Vec]
  [tests-prefix : String]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [test-mode : TestMode]
  [backend-target : be_state.CompilerBackendTarget]
  [manifest-dir : String]
  [package-owner : String]
  [deps : compiler_load.CompilerPkgDeps]
  [file-count : i64]
  [test-count : i64]
  [invocation : (&mut TestInvocation)])
  (:cold) : ResultTestPackageTotals
  (let
    [selected-sources : cli_svec.Vec
      (tltest-package-selected-integration-sources
        sources
        (owned_view.compiler-owned-shared-view tests-prefix)
        invocation)]
    (tltest-package-run-integration-sources-from
      selected-sources
      tests-prefix
      target
      roots
      opt-level
      backend-mode
      test-mode
      backend-target
      manifest-dir
      package-owner
      deps
      file-count
      test-count
      0
      invocation)))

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
        (tltest-package-summary-line test-mode file-count test-count invocation))
      0)
    (begin
      (cli_option.cli-tool-write-report
        (tltest-package-failed-summary-line
          file-count
          test-count
          failed-file-count))
      1)))

(define (tltest-run-package-integrations
  [integration-sources : cli_svec.Vec]
  [tests-prefix : String]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [test-mode : TestMode]
  [backend-target : be_state.CompilerBackendTarget]
  [manifest-dir : String]
  [package-owner : String]
  [deps : compiler_load.CompilerPkgDeps]
  [inline-file-count : i64]
  [inline-test-count : i64]
  [inline-failed-file-count : i64]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (match (tltest-package-run-integration-sources
    integration-sources
    tests-prefix
    target
    roots
    opt-level
    backend-mode
    test-mode
    backend-target
    manifest-dir
    package-owner
    deps
    0
    0
    invocation)
    [(Err status) status]
    [(Failed
        integration-file-count
        integration-test-count
        integration-failed-file-count)
      (tltest-package-finish
        test-mode
        (+ inline-file-count integration-file-count)
        (+ inline-test-count integration-test-count)
        (+ inline-failed-file-count integration-failed-file-count)
        invocation)]
    [(Ok integration-file-count integration-test-count)
      (tltest-package-finish
        test-mode
        (+ inline-file-count integration-file-count)
        (+ inline-test-count integration-test-count)
        inline-failed-file-count
        invocation)]))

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
          (compiler_load.clone-compiler-pkg-deps (& source-set.manifest.deps))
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
    [manifest : compiler_load.CompilerPkgManifest
      (owned_view.compiler-owned-shared-view source-set.manifest)]
    [manifest-dir : String
      (owned_view.compiler-owned-shared-view source-set.manifest-dir)]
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
    [tests-prefix : String
      (tltest-package-tests-prefix
        (owned_view.compiler-owned-shared-view manifest-dir))]
    (unless
      (tltest-host-isa-permits?
        (be_state.clone-compiler-backend-mode (& backend-mode))
        test-mode
        invocation)
      (return 1))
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
        (& cli-options)
        (& manifest))
        [(Ok) unit]
        [(Err failure)
          (return
            (build_run_core.source-tool-report-dependency-worker-failure
              failure))]))
    (let
      [production-status : i64
        (if invocation.tool.list-only
          0
          (tltest-package-check-entry
            (& source-set)
            (& roots)
            backend-target
            invocation))]
      (if (not (= production-status 0))
        production-status
        (let
          [excluded : (Array String 10)
            (tltest-package-reserved-test-dirs
              (tltest-package-manifest-managed-integration?
                (string.copy (& tests-prefix))))]
          (match (package_source_core.package-source-discover-tests-for
            "test"
            (owned_view.compiler-owned-shared-view source-set)
            (& excluded))
            [(Err message)
              (io.print-error
                (cdiag.compiler-diagnostic-tool-message (ToolDiscovery) message))
              1]
            [(Ok integration-sources)
              (match (tltest-package-run-sources
                source-set.sources
                tests-prefix
                (owned_view.compiler-owned-shared-view target)
                (owned_view.compiler-owned-shared-view roots)
                opt-level
                backend-mode
                test-mode
                backend-target
                (owned_view.compiler-owned-shared-view manifest-dir)
                (owned_view.compiler-owned-shared-view package-owner)
                (owned_view.compiler-owned-shared-view manifest.deps)
                0
                0
                invocation)
                [(Err status) status]
                [(Failed
                    inline-file-count
                    inline-test-count
                    inline-failed-file-count)
                  (tltest-run-package-integrations
                    integration-sources
                    tests-prefix
                    target
                    roots
                    opt-level
                    backend-mode
                    test-mode
                    backend-target
                    manifest-dir
                    package-owner
                    manifest.deps
                    inline-file-count
                    inline-test-count
                    inline-failed-file-count
                    invocation)]
                [(Ok inline-file-count inline-test-count)
                  (tltest-run-package-integrations
                    integration-sources
                    tests-prefix
                    target
                    roots
                    opt-level
                    backend-mode
                    test-mode
                    backend-target
                    manifest-dir
                    package-owner
                    manifest.deps
                    inline-file-count
                    inline-test-count
                    0
                    invocation)])]))))))

(define (tltest-check-file-loaded
  [source : String]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [backend-target : be_state.CompilerBackendTarget]
  [roots : cli_svec.Vec]
  [invocation : (& TestInvocation)])
  (:cold) : ResultTestFileCheck
  (match (tltest-build-harness
    (owned_view.compiler-owned-shared-view source)
    (owned_view.compiler-owned-shared-view decls)
    (owned_view.compiler-owned-shared-view paths)
    invocation)
    [(Harness program harness-paths count _)
      (cli_option.cli-tool-write-report
        (tltest-package-source-line
          (owned_view.compiler-owned-shared-view source)
          count))
      (if invocation.tool.list-only
        (Ok (tltest-list-loaded source decls paths invocation))
        (let
          [status : i64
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
                invocation))]
          (if (= status 0)
            (Ok count)
            (Err status))))]))

(define (tltest-check-file-source
  [source : String]
  [roots : cli_svec.Vec]
  [backend-target : be_state.CompilerBackendTarget]
  [invocation : (& TestInvocation)])
  (:cold) : ResultTestFileCheck
  (let
    [source-roots : cli_svec.Vec (tltest-source-roots (& source) roots)]
    [test-cfgs : sym_i64_env.SymI64Env (tltest-cfgs backend-target invocation)]
    (match (tltest-open-stdlib-tli-for-session!
      (& source)
      true
      (driver.compiler-driver-target-cfg-from-backend backend-target)
      (& source-roots)
      test-cfgs
      1
      false)
      [(Err tli-msg)
        (compiler_load.compiler-load-tli-release!)
        (io.print-error
          (cdiag.compiler-diagnostic-tool-message (ToolDiscovery) tli-msg))
        (Err 1)]
      [(Ok)
        (let
          [result : ResultTestFileCheck
            (match (driver.compiler-driver-load-file-with-runtime
              (owned_view.compiler-owned-shared-view source)
              (owned_view.compiler-owned-shared-view source-roots)
              test-cfgs)
              [(Ok decls paths _ _)
                (tltest-check-file-loaded
                  source
                  decls
                  paths
                  backend-target
                  source-roots
                  invocation)]
              [(Err diag)
                (io.print-error
                  (driver.compiler-driver-render-source-diagnostic (deref diag)))
                (Err 1)])]
          (compiler_load.compiler-load-tli-release!)
          result)])))

(define (tltest-run-file-loaded
  [source : String]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [invocation : (&mut TestInvocation)])
  (:cold) : ResultTestFileCheck
  (match (tltest-build-executable-harness
    (owned_view.compiler-owned-shared-view source)
    decls
    paths
    invocation)
    [(Harness program harness-paths count tests)
      (cli_option.cli-tool-write-report
        (tltest-package-source-line
          (owned_view.compiler-owned-shared-view source)
          count))
      (let
        [status : i64
          (if (= count 0)
            (tltest-no-tests-run
              source
              target
              program
              harness-paths
              roots
              opt-level
              backend-mode
              invocation)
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
        (if (= status 0)
          (Ok count)
          (if (and (> count 0) (= status 1))
            (Failed count)
            (Err status))))]))

(define (tltest-run-file-source
  [source : String]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [backend-target : be_state.CompilerBackendTarget]
  [invocation : (&mut TestInvocation)])
  (:cold) : ResultTestFileCheck
  (let
    [source-roots : cli_svec.Vec (tltest-source-roots (& source) roots)]
    [test-cfgs : sym_i64_env.SymI64Env (tltest-cfgs backend-target invocation)]
    (match (tltest-open-stdlib-tli-for-session!
      (& source)
      true
      (driver.compiler-driver-target-cfg-from-backend backend-target)
      (& source-roots)
      test-cfgs
      opt-level
      true)
      [(Err tli-msg)
        (compiler_load.compiler-load-tli-release!)
        (io.print-error
          (cdiag.compiler-diagnostic-tool-message (ToolDiscovery) tli-msg))
        (Err 1)]
      [(Ok)
        (let
          [result : ResultTestFileCheck
            (match (driver.compiler-driver-load-file-with-runtime
              (owned_view.compiler-owned-shared-view source)
              (owned_view.compiler-owned-shared-view source-roots)
              test-cfgs)
              [(Ok decls paths _ _)
                (tltest-run-file-loaded
                  source
                  target
                  source-roots
                  opt-level
                  backend-mode
                  decls
                  paths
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

(define (tltest-run-batch-check-path
  [source : String]
  [roots : cli_svec.Vec]
  [backend-target : be_state.CompilerBackendTarget]
  [invocation : (& TestInvocation)])
  (:cold) : i64
  (let
    [entry : TlTestEntry (tltest-entry-new)]
    [entry-result : i64
      (in-arena
        entry.owner
        (match (tltest-check-file-source source roots backend-target invocation)
          [(Err status) (- 0 status)]
          [(Failed count) (- 0 (+ tltest-failed-count-offset count))]
          [(Ok count) count]))]
    (tltest-entry-finish entry entry-result)))

(define (tltest-run-batch-check-paths-from
  [paths : cli_svec.Vec]
  [index : i64]
  [roots : cli_svec.Vec]
  [backend-target : be_state.CompilerBackendTarget]
  [file-count : i64]
  [test-count : i64]
  [invocation : (& TestInvocation)])
  (:cold) : i64
  (let
    [count : i64 (cli_svec.len (& paths))]
    [cursor : i64 index]
    [files : i64 file-count]
    [tests : i64 test-count]
    [status : i64 0]
    (while (and (= status 0) (< cursor count))
      (let
        [source : String (cli_svec.get (& paths) cursor "")]
        ;; Match compile --batch: isolate each entry in a destroyable scratch
        ;; arena. Lexical arena rewind keeps overflow chunks retired until the
        ;; owning arena is destroyed, so destroying the entry arena is
        ;; required for long one-process batches to stay bounded.
        [entry-result : i64
          (tltest-run-batch-check-path
            (owned_view.compiler-owned-shared-view source)
            (owned_view.compiler-owned-shared-view roots)
            backend-target
            invocation)]
        (if (< entry-result 0)
          (begin
            (io.print-error
              (str_cat.str-cat "test: batch source failed: " source))
            (io.print-error "\n")
            (set! status (- 0 entry-result)))
          (begin
            (+= files 1)
            (+= tests entry-result)
            (+= cursor 1)))))
    (if (= status 0)
      (begin
        (cli_option.cli-tool-write-report
          (tltest-batch-summary-line files tests invocation))
        0)
      status)))

(define (tltest-run-batch-check-paths
  [paths : cli_svec.Vec]
  [roots : cli_svec.Vec]
  [backend-target : be_state.CompilerBackendTarget]
  [file-count : i64]
  [test-count : i64]
  [invocation : (& TestInvocation)])
  (:cold) : i64
  (tltest-run-batch-check-paths-from
    paths
    0
    roots
    backend-target
    file-count
    test-count
    invocation))

(define (tltest-run-batch-check
  [paths : cli_svec.Vec]
  [target : String]
  [roots : cli_svec.Vec]
  [invocation : (& TestInvocation)])
  (:cold) : i64
  (compiler_load.compiler-load-session-cache-enable!)
  (compiler_load.compiler-load-session-program-cache-disable!)
  (driver.compiler-driver-reset-file-state!)
  (match (build_run_core.source-tool-parse-target
    (owned_view.compiler-owned-shared-view target))
    [(Err message)
      (io.print-error
        (cdiag.compiler-diagnostic-tool-message (ToolUsage) message))
      1]
    [(Ok backend-target)
      (let
        [status : i64
          (begin
            (if invocation.tool.prefix-cache-stats
              (tc_core.tc-prefix-snapshot-cache-clear!)
              unit)
            (tltest-run-batch-check-paths
              paths
              roots
              backend-target
              0
              0
              invocation))]
        (if invocation.tool.prefix-cache-stats
          (tc_core.tc-prefix-snapshot-cache-print-stats "test-check-batch")
          unit)
        status)]))

(define (tltest-run-batch-run-path
  [source : String]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [backend-target : be_state.CompilerBackendTarget]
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
          invocation)
          [(Err status) (- 0 status)]
          [(Failed count) (- 0 (+ tltest-failed-count-offset count))]
          [(Ok count) count]))]
    (tltest-entry-finish entry entry-result)))

(define (tltest-run-batch-run-paths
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
    [cursor : i64 0]
    [files : i64 0]
    [tests : i64 0]
    [failed-files : i64 0]
    [fatal-status : i64 0]
    (while (and (= fatal-status 0) (< cursor count))
      (let
        [source : String (cli_svec.get (& paths) cursor "")]
        [entry-result : i64
          (tltest-run-batch-run-path
            (owned_view.compiler-owned-shared-view source)
            (owned_view.compiler-owned-shared-view target)
            (owned_view.compiler-owned-shared-view roots)
            opt-level
            backend-mode
            backend-target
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
                (str_cat.str-cat "\ntest: batch source failed: " source))
              (io.print-error "\n")
              (set! fatal-status (- 0 entry-result)))
            (begin
              (+= files 1)
              (+= tests entry-result)
              (+= cursor 1))))))
    (if (= fatal-status 0)
      (begin
        (cli_option.cli-tool-write-report
          (tltest-batch-run-summary-line files tests failed-files))
        (if (= failed-files 0)
          0
          1))
      fatal-status)))

(defenum InlineCombinedLoad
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

(define (tltest-combined-push-decls!
  [dst-decls : (&mut ast.AstDeclList)]
  [dst-paths : (&mut ast.AstDeclPathList)]
  [src-decls : ast.AstDeclList]
  [src-paths : ast.AstDeclPathList])
  (:cold) : unit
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
  (if (tltest-combined-has-duplicate-paths? paths cwd)
    (CombinedLoadErr "duplicate batch path")
    (match (driver.compiler-driver-load-runtime-prelude-and-profile-state
      (cli_svec.clone-vec effective-roots)
      cfgs
      (profile_state.compiler-profile-state-new))
      [(Err _) (CombinedLoadErr "prelude load failed")]
      [(Ok prelude-decls prelude-paths _ prelude-seen)
        (let
          [acc-decls : ast.AstDeclList (ast.ast-decl-list-new)]
          [acc-paths : ast.AstDeclPathList (ast.ast-decl-path-list-new)]
          [seen : sym_i64_env.SymI64Env prelude-seen]
          [count : i64 (cli_svec.len paths)]
          [used-names : tltest_name_map.Map
            (tltest_name_map.with-capacity (+ count 16))]
          [err-msg : String ""]
          (tltest-combined-push-decls!
            (&mut acc-decls)
            (&mut acc-paths)
            prelude-decls
            prelude-paths)
          ;; Hold surface-summary load depth > 0 across all files in the combined
          ;; chunk so later files do not reset earlier modules' surface summaries
          ;; or miss cross-file import deduplication.
          ;;
          ;; Load paths[1..count-1] first in their canonical named modules, then
          ;; load paths[0] last. If paths[0] is not a stdlib module and was not
          ;; already imported by paths[1..count-1], load it in the root module
          ;; (matching single-file entry semantics, which preserves cross-module
          ;; macro type-name resolution for the chunk's primary test suite).
          (compiler_load.compiler-load-surface-summary-load-enter!)
          (let
            [cursor : i64 1]
            (while (and
              (= (string.string-length (& err-msg)) 0)
              (< cursor count))
              (let
                [source : String (cli_svec.get paths cursor "")]
                [mod-name : String
                  (tltest-combined-canonical-module-name
                    (& source)
                    cwd
                    effective-roots
                    cursor
                    (&mut used-names))]
                [mod-id : i64
                  (compiler_load.compiler-load-parse-context-name-id
                    (& mod-name))]
                (match (compiler_load.compiler-load-file-with-paths-and-roots-expect-cfg-fallback
                  (& source)
                  seen
                  effective-roots
                  (No)
                  cfgs
                  (string.copy (& mod-name))
                  (& mod-name))
                  [(Ok file-decls file-paths file-modules next-seen)
                    (if (tltest-combined-load-collided?
                      (& seen)
                      target-map
                      cwd
                      mod-id
                      (& file-decls)
                      (& file-modules)
                      cursor)
                      (set!
                        err-msg
                        (str_cat.str-cat "module collision for " source))
                      (begin
                        (tltest-combined-push-decls!
                          (&mut acc-decls)
                          (&mut acc-paths)
                          file-decls
                          file-paths)
                        (set! seen next-seen)
                        (+= cursor 1)))]
                  [(Err _)
                    (set! err-msg (str_cat.str-cat "load failed for " source))]))))
          (when
            (and (= (string.string-length (& err-msg)) 0) (> count 0))
            (let
              [source0 : String (cli_svec.get paths 0 "")]
              [norm0 : String
                (compiler_load.compiler-load-normalize-path (& source0))]
              [mod-name0 : String
                (tltest-combined-canonical-module-name
                  (& source0)
                  cwd
                  effective-roots
                  0
                  (&mut used-names))]
              [mod-id0 : i64
                (compiler_load.compiler-load-parse-context-name-id
                  (& mod-name0))]
              [already-seen? : bool
                (compiler_load.compiler-load-seen-module-contains?
                  seen
                  (& mod-name0)
                  mod-id0)]
              [use-root-module? : bool
                (and
                  (not already-seen?)
                  (not (compiler_load.compiler-load-stdlib-import? (& norm0))))]
              [source-mod-fallback0 : String
                (if use-root-module?
                  ""
                  (string.copy (& mod-name0)))]
              (when
                use-root-module?
                (ast.ast-decl-list-push
                  (&mut acc-decls)
                  (ast.ast-decl-module-id (tltest-empty-name-id)))
                (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                  (&mut acc-paths)
                  (string.copy (& source0))
                  cbi.compiler-builtin-id-fix-empty
                  (compiler_load.compiler-load-source-path-id (& source0))))
              (match (compiler_load.compiler-load-file-with-paths-and-roots-expect-cfg-fallback
                (& source0)
                seen
                effective-roots
                (No)
                cfgs
                (string.copy (& mod-name0))
                (& source-mod-fallback0))
                [(Ok file-decls file-paths file-modules next-seen)
                  (if (tltest-combined-load-collided?
                    (& seen)
                    target-map
                    cwd
                    mod-id0
                    (& file-decls)
                    (& file-modules)
                    0)
                    (set!
                      err-msg
                      (str_cat.str-cat "module collision for " source0))
                    (begin
                      (tltest-combined-push-decls!
                        (&mut acc-decls)
                        (&mut acc-paths)
                        file-decls
                        file-paths)
                      (set! seen next-seen)))]
                [(Err _)
                  (set! err-msg (str_cat.str-cat "load failed for " source0))])))
          (compiler_load.compiler-load-surface-summary-load-exit!)
          (if (= (string.string-length (& err-msg)) 0)
            (CombinedLoaded acc-decls acc-paths)
            (CombinedLoadErr err-msg)))])))

(define (tltest-combined-decl-kind [decl : (& ast.AstDecl)])
  (:cold) : i64
  (match decl
    [(Test _ _ _ _) 0]
    [(Module _) 1]
    [(or (IncludeStr _ _) (IncludeStrComptime _ _) (IncludeStrLzss _ _)
         (IncludeBin _ _))
      2]
    [_
      (if (tltest-main-decl? decl)
        2
        3)]))

(define (tltest-combined-module-id-ref
  [decl : (& ast.AstDecl)]
  [fallback : i64])
  (:cold) : i64
  (match decl
    [(Module name) name]
    [_ fallback]))

(define (tltest-collect-combined
  [target-map : (& tltest_name_map.Map)]
  [cwd : (& cwd str)]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [invocation : (& TestInvocation)])
  (:cold) : InlineCombinedCollect
  (let
    [cur-decls : ast.AstDeclList decls]
    [cur-paths : ast.AstDeclPathList paths]
    [runtime-decls-out : ast.AstDeclList (ast.ast-decl-list-new)]
    [runtime-paths-out : ast.AstDeclPathList (ast.ast-decl-path-list-new)]
    [test-items : (__tl_dyn-array InlineTest) (__tl_make-array InlineTest 0)]
    [test-file-indices : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    [current-module : i64 (tltest-empty-name-id)]
    [done : bool false]
    (while (not done)
      (match (ast.ast-decl-list-step cur-decls)
        [(Nil) (set! done true)]
        [(Cons decl rest-decls)
          (let
            [decl-owner-id : i64
              (ast.ast-decl-path-list-owner-id (& cur-paths) 0 current-module)]
            [decl-prov-id : i64
              (ast.ast-decl-path-list-provenance-id
                (& cur-paths)
                0
                decl-owner-id)]
            [decl-path : String ""]
            (match (ast.ast-decl-path-list-step cur-paths)
              [(Cons path path-rest)
                (set! decl-path path)
                (set! cur-paths path-rest)]
              [(Nil) (set! cur-paths (ast.ast-decl-path-list-new))])
            (let
              [kind : i64 (tltest-combined-decl-kind (& decl))]
              (cond
                [(= kind 0)
                  (match decl
                    [(Test name body-box metadata span)
                      (let
                        [file-idx : i64
                          (tltest-combined-path-file-index
                            target-map
                            cwd
                            (& decl-path))]
                        (when
                          (and
                            (>= file-idx 0)
                            (tltest-test-name-selected?
                              (ci.intern-str name)
                              invocation))
                          (let
                            [test-count : i64 (array-length test-items)]
                            [private-name : String
                              (tltest-private-name test-count)]
                            [private-id : i64
                              (ci.intern-generated-name (& private-name))]
                            (__tl_array-push!
                              test-items
                              (Case
                                (ci.intern-str name)
                                decl-path
                                current-module
                                decl-prov-id
                                (tltest-source-line span)
                                body-box
                                private-name
                                private-id
                                (tltest-private-call-id
                                  current-module
                                  private-id)
                                (tltest-test-selection metadata invocation)
                                (ast.ast-test-metadata-timeout-ms metadata)
                                (ast.ast-test-metadata-should-fail metadata)))
                            (__tl_array-push! test-file-indices file-idx))))]
                    [_ unit])]
                [(= kind 1)
                  (set!
                    current-module
                    (tltest-combined-module-id-ref (& decl) current-module))
                  (ast.ast-decl-list-push (&mut runtime-decls-out) decl)
                  (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                    (&mut runtime-paths-out)
                    decl-path
                    decl-owner-id
                    decl-prov-id)]
                [(= kind 2) unit]
                [else
                  (ast.ast-decl-list-push (&mut runtime-decls-out) decl)
                  (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                    (&mut runtime-paths-out)
                    decl-path
                    decl-owner-id
                    decl-prov-id)])))
          (set! cur-decls rest-decls)]))
    (CombinedCollect
      runtime-decls-out
      runtime-paths-out
      test-items
      test-file-indices)))

(define (tltest-combined-file-runner-id [file-index : i64])
  (:cold) : i64
  (ci.intern-generated-name
    (& (str_cat.str-cat "__tl_inline_file_" (string.int->string file-index)))))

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
    [file-count : i64 (cli_svec.len paths)]
    [file-counts : (__tl_dyn-array i64) (__tl_make-array i64 file-count)]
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
              [(CombinedLoadErr _) 1]
              [(CombinedLoaded loaded-decls loaded-paths)
                (match (tltest-collect-combined
                  (& target-map)
                  (& cwd)
                  loaded-decls
                  loaded-paths
                  invocation)
                  [(CombinedCollect
                      runtime-decls
                      runtime-paths
                      all-tests
                      test-file-indices)
                    (let
                      [total-tests : i64 (array-length all-tests)]
                      [file-test-heads : (__tl_dyn-array i64)
                        (__tl_make-array i64 file-count)]
                      [next-tests : (__tl_dyn-array i64)
                        (__tl_make-array i64 total-tests)]
                      [dropped-tests? : bool
                        (let
                          [dropped : bool false]
                          [f : i64 0]
                          (for [j (iterator.range 0 file-count)]
                            (set! (array-ref file-counts j) 0)
                            (set! (array-ref file-test-heads j) -1))
                          ;; Prepend in reverse collection order so each file's
                          ;; runner sees the original order before any shuffle.
                          (for [j (iterator.range 0 total-tests)]
                            (let
                              [t : i64 (- (- total-tests 1) j)]
                              [idx : i64 (array-ref test-file-indices t)]
                              (when
                                (and (>= idx 0) (< idx file-count))
                                (set!
                                  (array-ref next-tests t)
                                  (array-ref file-test-heads idx))
                                (set! (array-ref file-test-heads idx) t)
                                (set!
                                  (array-ref file-counts idx)
                                  (+ (array-ref file-counts idx) 1)))))
                          (unless
                            (tltest-selection-set? invocation)
                            (while (and (not dropped) (< f file-count))
                              (when
                                (= (array-ref file-counts f) 0)
                                (let
                                  [file-source : String
                                    (cli_svec.get paths f "")]
                                  (when
                                    (and
                                      (io.file-exists?
                                        (string.copy (& file-source)))
                                      (tltest-source-has-inline-tests?
                                        (& file-source)))
                                    (set! dropped true))))
                              (+= f 1)))
                          dropped)]
                      (if dropped-tests?
                        1
                        (let
                          [session : cis.InternStructuralSessionHandle
                            (tltest-active-structural-session)]
                          [reachable : tltest_name_map.Map
                            (tltest-reachable-names
                              session
                              (& runtime-decls)
                              (& all-tests))]
                          (match (tltest-prune-runtime-decls-in
                            session
                            runtime-decls
                            runtime-paths
                            ""
                            true
                            (& reachable)
                            (ast.ast-decl-list-new)
                            (ast.ast-decl-path-list-new))
                            [(Decls out-decls out-paths)
                              (let
                                [harness-decls : ast.AstDeclList out-decls]
                                [harness-paths : ast.AstDeclPathList out-paths]
                                [runner-ids : (__tl_dyn-array i64)
                                  (__tl_make-array i64 file-count)]
                                [harness-path : String
                                  "<combined test harness>"]
                                ;; Emit every collected inline test function in its owning module.
                                (for [t (iterator.range 0 total-tests)]
                                  (let
                                    [test : InlineTest
                                      (clone-inline-test
                                        (& (array-ref all-tests t)))]
                                    (match test
                                      [(Case
                                        _
                                        path
                                        module-id
                                        provenance-id
                                        _
                                        body
                                        _
                                        private-id
                                        _
                                        _
                                        _
                                        _)
                                        (ast.ast-decl-list-push
                                          (&mut harness-decls)
                                          (ast.ast-decl-module-id module-id))
                                        (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                                          (&mut harness-paths)
                                          (string.copy (& path))
                                          module-id
                                          provenance-id)
                                        (ast.ast-decl-list-push
                                          (&mut harness-decls)
                                          (ast.ast-decl-def-fn-id
                                            private-id
                                            (ast.ast-param-list-new)
                                            (Unit)
                                            body))
                                        (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                                          (&mut harness-paths)
                                          path
                                          module-id
                                          provenance-id)])))
                                ;; Switch to root module and import stdlib.runtime for suite helpers.
                                (ast.ast-decl-list-push
                                  (&mut harness-decls)
                                  (ast.ast-decl-module-id
                                    (tltest-empty-name-id)))
                                (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                                  (&mut harness-paths)
                                  (string.copy (& harness-path))
                                  cbi.compiler-builtin-id-fix-empty
                                  (tltest-generated-harness-provenance-id))
                                (ast.ast-decl-list-push
                                  (&mut harness-decls)
                                  (Import
                                    (ast.ast-decl-meta-runtime-with-aggregate-markers
                                      0)
                                    (Spec
                                      (Module)
                                      "stdlib.runtime"
                                      (Some
                                        cbi.compiler-builtin-id-runtime-module)
                                      (Some (tltest-runtime-import-alias-id))
                                      (box (ast.ast-decl-span-fallback)))))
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
                                    [file-source : String
                                      (cli_svec.get paths f "")]
                                    [t : i64 (array-ref file-test-heads f)]
                                    (while (>= t 0)
                                      (__tl_array-push!
                                        file-tests
                                        (clone-inline-test
                                          (& (array-ref all-tests t))))
                                      (set! t (array-ref next-tests t)))
                                    (tltest-shuffle-tests!
                                      (&mut file-tests)
                                      invocation)
                                    (let
                                      [runner-id : i64
                                        (tltest-combined-file-runner-id f)]
                                      (set! (array-ref runner-ids f) runner-id)
                                      (ast.ast-decl-list-push
                                        (&mut harness-decls)
                                        (ast.ast-decl-def-fn-id
                                          runner-id
                                          (ast.ast-param-list-new)
                                          (I64)
                                          (tltest-file-runner-expr
                                            (& file-tests)))))
                                    (set!
                                      (array-ref per-file-tests f)
                                      file-tests)
                                    (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                                      (&mut harness-paths)
                                      file-source
                                      cbi.compiler-builtin-id-fix-empty
                                      (tltest-generated-harness-provenance-id))))
                                (ast.ast-decl-list-push
                                  (&mut harness-decls)
                                  (tltest-combined-main-decl
                                    (& runner-ids)
                                    file-count))
                                (ast.ast-decl-path-list-push-with-owner-and-provenance-id
                                  (&mut harness-paths)
                                  (string.copy (& harness-path))
                                  cbi.compiler-builtin-id-fix-empty
                                  (tltest-generated-harness-provenance-id))
                                (let
                                  [base-program : ast.AstProgram
                                    (tltest-program-with-print-runtime
                                      (ast.ast-program harness-decls)
                                      backend-target)]
                                  [base-paths : ast.AstDeclPathList
                                    (tltest-paths-with-print-runtime
                                      backend-target
                                      harness-paths)]
                                  [lower-state : lower.CompilerLowerState
                                    (lower.compiler-lower-state-new)]
                                  [legacy-roots : cli_svec.Vec
                                    (cli_svec.clone-vec (& effective-roots))]
                                  [first-source : String
                                    (cli_svec.get paths 0 "")]
                                  [status : i64
                                    (match (tltest-add-protocol
                                      base-program
                                      base-paths
                                      cfgs)
                                      [(Decls compiled-decls compiled-paths)
                                        (match (lower.lower-compiler-program-with-decl-paths-mode-cache-and-state
                                          lower-state
                                          (string.copy (& first-source))
                                          (ast.ast-program compiled-decls)
                                          compiled-paths
                                          (tltest-harness-lower-mode
                                            backend-target
                                            backend-mode)
                                          (cli_svec.clone-vec (& legacy-roots))
                                          cfgs
                                          (compiler_typecheck_api.compiler-typecheck-prefix-cache-scope
                                            "typecheck-prefix-test-cli"
                                            legacy-roots
                                            cfgs))
                                          [(Err diag)
                                            (io.print-error
                                              (str_cat.str-cat
                                                "test: --combined diagnostic: "
                                                (driver.compiler-driver-render-source-diagnostic
                                                  (tltest-harness-compile-diagnostic
                                                    (deref diag)))
                                                "\n"))
                                            2]
                                          [(Ok ir spans lowered-state)
                                            (let
                                              [hydrated-ir : ir.CompilerIrProgram
                                                (tltest-hydrate-and-finish-tli-serial!
                                                  ir
                                                  opt-level)]
                                              [link-inputs : build_run_core.SourceToolLinkInputs
                                                (build_run_core.source-tool-link-inputs-with-hydrated-archives
                                                  (build_run_core.source-tool-link-inputs-empty))]
                                              (match (build_run_core.source-tool-link-program
                                                (build_run_core.SourceToolLinkRequest
                                                  (string.copy (& first-source))
                                                  (Lowered
                                                    hydrated-ir
                                                    spans
                                                    lowered-state
                                                    true)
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
                                  (lower.compiler-lower-state-reset!
                                    lower-state)
                                  (lower.compiler-lower-arena-state-release!
                                    (lower.compiler-lower-state-arenas
                                      lower-state))
                                  status))]))))])])]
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
      (let
        [source : String (cli_svec.get paths file "")]
        [tests : (& files (__tl_dyn-array InlineTest))
          (& (array-ref per-file-tests file))]
        [count : i64 (array-length tests)]
        (cli_option.cli-tool-write-report
          (tltest-package-source-line (string.copy (& source)) count))
        (+= total-tests count)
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
          (+= failed-files 1))))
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
            (build_run_core.source-tool-clean-temp-files files true)
            (cond
              [(< result 0) (- (- 0 result) 1)]
              [(= result 4) 1]
              [else
                (io.print-error
                  (str_cat.str-cat
                    "test: --combined fallback to single-file mode ("
                    (tltest-combined-failure-label result)
                    ")\n"))
                (tltest-run-batch-run-paths
                  paths
                  target
                  roots
                  opt-level
                  backend-mode
                  backend-target
                  invocation)]))]))))

(define (tltest-run-batch-run
  [paths : cli_svec.Vec]
  [target : String]
  [roots : cli_svec.Vec]
  [opt-level : i64]
  [backend-mode : be_state.CompilerBackendMode]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (compiler_load.compiler-load-session-cache-enable!)
  (compiler_load.compiler-load-session-program-cache-disable!)
  (driver.compiler-driver-reset-file-state!)
  (match (build_run_core.source-tool-parse-target
    (owned_view.compiler-owned-shared-view target))
    [(Err message)
      (io.print-error
        (cdiag.compiler-diagnostic-tool-message (ToolUsage) message))
      1]
    [(Ok backend-target)
      (if invocation.tool.prefix-cache-stats
        (tc_core.tc-prefix-snapshot-cache-clear!)
        unit)
      (let
        [status : i64
          (if invocation.tool.combined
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
              invocation))]
        (if invocation.tool.prefix-cache-stats
          (tc_core.tc-prefix-snapshot-cache-print-stats "test-run-batch")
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
      true)
    true))

(define (tltest-run-config-ready
  [config : TestConfig]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (match config
    [(File source target backend-mode roots opt-level test-mode)
      (match (build_run_core.source-tool-parse-target
        (owned_view.compiler-owned-shared-view target))
        [(Err message)
          (io.print-error
            (cdiag.compiler-diagnostic-tool-message (ToolUsage) message))
          1]
        [(Ok backend-target)
          (let
            [test-cfgs : sym_i64_env.SymI64Env
              (tltest-cfgs backend-target invocation)]
            [require-archive : bool
              (and
                (not invocation.tool.list-only)
                (not (tltest-check-mode? test-mode)))]
            (match (tltest-open-stdlib-tli-for-session!
              (& source)
              true
              (driver.compiler-driver-target-cfg-from-backend backend-target)
              (& roots)
              test-cfgs
              opt-level
              require-archive)
              [(Err tli-msg)
                (compiler_load.compiler-load-tli-release!)
                (io.print-error
                  (cdiag.compiler-diagnostic-tool-message
                    (ToolDiscovery)
                    tli-msg))
                1]
              [(Ok)
                (let
                  [status : i64
                    (match (driver.compiler-driver-load-file-with-runtime
                      (owned_view.compiler-owned-shared-view source)
                      (owned_view.compiler-owned-shared-view roots)
                      test-cfgs)
                      [(Ok decls paths _ _)
                        (if invocation.tool.list-only
                          (let
                            [count : i64
                              (tltest-list-loaded source decls paths invocation)]
                            (cli_option.cli-tool-write-report
                              (tltest-list-summary-line count))
                            0)
                          (match (tltest-build-harness-with-session
                            (tltest-active-structural-session)
                            (owned_view.compiler-owned-shared-view source)
                            (owned_view.compiler-owned-shared-view decls)
                            (owned_view.compiler-owned-shared-view paths)
                            invocation
                            (not (tltest-check-mode? test-mode)))
                            [(Harness program harness-paths count tests)
                              (if (= count 0)
                                (match test-mode
                                  [(Check)
                                    (tltest-no-tests-check
                                      source
                                      decls
                                      paths
                                      roots
                                      backend-target
                                      invocation)]
                                  [(Run)
                                    (tltest-no-tests-run
                                      source
                                      target
                                      program
                                      harness-paths
                                      roots
                                      opt-level
                                      backend-mode
                                      invocation)])
                                (match test-mode
                                  [(Check)
                                    (tltest-check-only
                                      (string.copy (& source))
                                      (tltest-diagnostic-source
                                        source
                                        (& decls)
                                        (& paths))
                                      program
                                      harness-paths
                                      count
                                      backend-target
                                      roots
                                      invocation)]
                                  [(Run)
                                    (tltest-run-direct
                                      source
                                      program
                                      harness-paths
                                      roots
                                      target
                                      opt-level
                                      backend-mode
                                      (& tests)
                                      invocation)]))]))]
                      [(Err diag)
                        (io.print-error
                          (driver.compiler-driver-render-source-diagnostic
                            (deref diag)))
                        1])]
                  (compiler_load.compiler-load-tli-release!)
                  status)]))])]
    [(Batch paths target backend-mode roots opt-level test-mode)
      (if invocation.tool.list-only
        (tltest-run-batch-check paths target roots invocation)
        (match test-mode
          [(Check) (tltest-run-batch-check paths target roots invocation)]
          [(Run)
            (tltest-run-batch-run
              paths
              target
              roots
              opt-level
              backend-mode
              invocation)]))]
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
  [config : TestConfig]
  [invocation : (& TestInvocation)])
  (:cold) : bool
  (match config
    [(or (File _ _ backend-mode _ _ test-mode)
         (Batch _ _ backend-mode _ _ test-mode))
      (tltest-host-isa-permits? backend-mode test-mode invocation)]
    [(Package _ _ _ _) true]))

(define (tltest-run-config
  [config : TestConfig]
  [invocation : (&mut TestInvocation)])
  (:cold) : i64
  (if (tltest-config-host-isa-permits?
    (owned_view.compiler-owned-shared-view config)
    invocation)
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
        (tltest-run-config-ready config invocation))
      1)
    1))

;; Run the `test` command over arguments starting at `start`.
(define (tltest-run-from [start : i64] [count : i64])
  (:cold) : i64
  (let
    [invocation : TestInvocation (tltest-invocation)]
    (match (tltest-config-from start count (&mut invocation))
      [(Ok config)
        (set! invocation.compiler.paths.debug-info invocation.compiler.debug)
        (compiler_load.compiler-command-session-finish
          (compiler_load.compiler-command-session-enter
            (& invocation.compiler.paths))
          (tltest-run-config config (&mut invocation)))]
      [(Err message)
        (io.print-error
          (cdiag.compiler-diagnostic-tool-message (ToolUsage) message))
        1]
      [(ReadError message)
        (io.print-error
          (cdiag.compiler-diagnostic-tool-message (ToolRead) message))
        1])))