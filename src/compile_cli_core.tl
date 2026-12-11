;; compile_cli_core.tl - Main-free selfhost compile/check core.
;;
;; Wraps compiler_driver_core.tl's input/output API with the selfhost compile CLI:
;; `compile <file.tl> [-o <file>] [--emit-ir] [--pic] [--no-entry] [--target <target>]
;; [--opt-level <0|1|2|s> -Os] [--backend-mode scalar] [--stdlib-root <dir>...]
;; [--cfg <name>...] [--profile-allocations]`,
;; plus `check <file.tl> [--stdlib-root <dir>...]`.
;; Bootstrap scripts drive the compiler through this `compile` subcommand.
;; `--backend-mode scalar`, `avx2`, and `avx512` are accepted by the selfhost
;; compiler.
;; `--emit-ir` writes a deterministic TypeLisp-owned IR summary. `--dump-ir`
;; writes textual IR, optionally at an `after-<pass>` boundary; `--trace-passes`
;; and `--verify-ir` expose optimizer diagnostics without changing normal
;; compilation.
;; `--pic` writes runtime-free, no-entry PIC assembly plus `<output>.fixups`.
;; `--no-entry` writes ordinary assembly without a program entry point, for a
;; module that defines no `main` (#7071); it also applies to every `--batch`
;; entry.
;;
;; This is a main-free core (like the other `*_cli_core.tl` modules): the entry
;; `compile-cli-run [count]` reads the filtered argv from the public dispatcher.
(import compiler_backend_operands as be_operand)
(import compiler_backend_program_facts as be_facts)
(import compiler_backend_state as be_state)
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(import stdlib.arena)
(import stdlib.byte_buf)
(import stdlib.env)
(import stdlib.io)
(import stdlib.fs)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as batch_paths)
(import stdlib.vector)
(import (vector.vector String) as cli_svec)
(import cli_option_core as cli_option)
(import cli_event_core as events)
(import build_run_core)
(import compiler_target_cfg_core as target_cfg)
(import compiler_allocation_profile as allocation_profile)
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import compiler_ast_types as ast))
(import compiler_backend_peephole as be_peephole)
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import compiler_build_identity as build_identity))
(import compiler_diagnostic as cdiag)
(import compiler_load as load)
(import compiler_intern as ci)
(import compiler_lower as lower)
(import compiler_optimize as opt)
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import compiler_symbols as csym))
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import compiler_tli_codec as tli_codec))
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import compiler_tli_extract as tli_extract))
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import compiler_tli_types as tli_types))
(import compiler_driver_core)
(import tli_cli_core as tli_cli)
(cfg
  embedded-stdlib-tlci
  (import compiler_embedded_stdlib_tlci as embedded_tlci))
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import compiler_typecheck_api as tc_api))
(import compiler_typecheck_core as tc_core)
(import compiler_windows_coff_core)
(import doc_test)
(import test_cli_core)
(import stdlib.string)
(import source_text_core as source_text)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.text_buf)
(import sym_i64_env)
(cfg
  compile-startup-profile
  (import compiler_startup_profile as startup_profile))

(defenum ResultCompileCliBatchEntryList
  (:must-use)
  ;; Batch entries occupy adjacent input/assembly/object slots in this
  ;; generated vector. An empty object slot denotes a two-field row.
  ;; Reuse the CLI string vector to stay within the stage-0 allocation budget.
  (Ok cli_svec.Vec)
  (Err i64))

(defenum ResultCompileCliWindowsBatchEntryList
  (:must-use)
  ;; Windows artifact rows occupy input/object/assembly/mode slots. `mode` is
  ;; either `auto` (the normalized three-field default) or `force-assembly`.
  (Ok cli_svec.Vec)
  (Err i64))

(defenum ResultCompileCliWindowsBatchEntry
  (:must-use)
  (Ok String String String)
  (Err i64))

(defstruct CompileCliRequest
  (allocation-profile bool)
  (no-entry bool)
  (dump-ir bool)
  (dump-ir-pass String)
  (verify-ir bool)
  (trace-passes bool)
  (prefix-cache-stats bool)
  (paths cli_option.CompilerInvocationPaths)
  (shared-object bool)
  ;; The running `--profile-allocations` session; jobs this command creates
  ;; report to it.
  (allocation-profile-session allocation_profile.CompilerAllocationProfile))

(define (compile-cli-request) : CompileCliRequest
  (CompileCliRequest
    false
    false
    false
    ""
    false
    false
    false
    (cli_option.clone-compiler-invocation-paths
      (& load.compiler-load-process-invocation-paths))
    (compile-cli-shared-object-requested?)
    (allocation_profile.compiler-allocation-profile-none)))

(defenum CompileCliConfig
  (Config
    String
    String
    bool
    bool
    bool
    be_state.CompilerBackendTarget
    cli_svec.Vec
    cli_svec.Vec
    be_state.CompilerBackendMode
    i64))

(defstruct CompileCliEmitTliConfig
  (input-path String)
  (output-path String)
  (target be_state.CompilerBackendTarget)
  (stdlib-roots cli_svec.Vec)
  (cfgs cli_svec.Vec))

(defenum CompileCliBatchConfig
  (Config
    String
    bool
    bool
    be_state.CompilerBackendTarget
    cli_svec.Vec
    cli_svec.Vec
    be_state.CompilerBackendMode
    i64
    bool
    String))

(defenum ResultCompileCliConfig
  (:must-use)
  (Ok CompileCliConfig)
  (EmitTli CompileCliEmitTliConfig)
  (Err String))

(defenum ResultCompileCliBatchConfig
  (:must-use)
  (Ok CompileCliBatchConfig)
  (Err String))

(defenum CompileCliAction
  (:must-use)
  (Run CompileCliConfig)
  (EmitTli CompileCliEmitTliConfig)
  (Batch CompileCliBatchConfig)
  (Error String))

(define (compile-cli-path-separator? [c : char])
  (:cold) : bool
  (or (= c '/') (= c '\\')))

(define (compile-cli-after-pass? [value : String])
  (:cold) : bool
  (and
    (> (string.string-length value) 6)
    (source_text.starts-with? value "after-")))

(define (compile-cli-default-output-with-extension
  [input-path : String]
  [extension : String])
  (:cold) : String
  (let
    [n : i64 (string.string-length input-path)]
    [last-dot : i64 -1]
    [last-sep : i64 -1]
    (for [i (iterator.range 0 n)]
      (let
        [c : char (string.string-ref input-path i)]
        (if (= c '.')
          (set! last-dot i)
          (set! last-dot last-dot))
        (if (compile-cli-path-separator? c)
          (set! last-sep i)
          (set! last-sep last-sep))))
    (if (> last-dot last-sep)
      (str_cat.str-cat (string.substring input-path 0 last-dot) extension)
      (str_cat.str-cat input-path extension))))

(define (compile-cli-default-output [input-path : String])
  (:cold) : String
  (compile-cli-default-output-with-extension input-path ".s"))

(define (compile-cli-default-ir-output [input-path : String])
  (:cold) : String
  (compile-cli-default-output-with-extension input-path ".ir"))

(define (compile-cli-default-tli-output [input-path : String])
  (:cold) : String
  (compile-cli-default-output-with-extension input-path ".tli"))

(define (compile-cli-common-option!
  [options : (&mut options cli_option.CliCompileOptions)]
  [args : (&mut args cli_option.CliArgs)]
  [request : (&mut CompileCliRequest)])
  (:cold) : bool
  (if (or
    (cli_option.cli-compile-option! options args)
    (tli_cli.tli-sysroot-option! (&mut request.paths.sysroot) args)
    (tli_cli.tli-extra-tli-option! (&mut request.paths) args "compile"))
    true
    (cond
      [(string.eq args.name "--profile-allocations")
        (if request.allocation-profile
          (cli_option.cli-args-fail!
            args
            "compile: --profile-allocations was provided more than once")
          (set! request.allocation-profile true))
        true]
      [(string.eq args.name "--verify-ir")
        (if request.verify-ir
          (cli_option.cli-args-fail!
            args
            "compile: --verify-ir was provided more than once")
          (set! request.verify-ir true))
        true]
      [else false])))

(define (compile-cli-unknown-argument! [args : (&mut args cli_option.CliArgs)])
  (:cold) : unit
  (if (cli_option.cli-flag? args.arg)
    (cli_option.cli-args-fail-arg! args "compile: unknown flag ")
    (cli_option.cli-args-fail-arg! args "compile: unexpected argument ")))

(define (compile-cli-no-entry-option!
  [args : (&mut args cli_option.CliArgs)]
  [request : (&mut CompileCliRequest)])
  (:cold) : unit
  (if request.no-entry
    (cli_option.cli-args-fail!
      args
      "compile: --no-entry was provided more than once")
    (set! request.no-entry true)))

(define (compile-cli-dump-ir-option!
  [args : (&mut cli_option.CliArgs)]
  [request : (&mut CompileCliRequest)])
  (:cold) : unit
  (set! request.dump-ir true)
  (set! request.dump-ir-pass "")
  ;; An optional `after-<pass>` value selects the dump point.
  (when
    (and
      (< args.next args.count)
      (compile-cli-after-pass? (cli_option.cli-args-at args args.next)))
    (let
      [value : String (cli_option.cli-args-at args args.next)]
      (set!
        request.dump-ir-pass
        (string.substring value 6 (- (string.string-length value) 6)))
      (+= args.next 1))))

(define (compile-cli-file-options)
  (:cold) : String
  (str_cat.str-cat
    "--stdlib-root <dir> --max-errors <n> --cfg <name> --target <target> --opt-level <0|1|2|s> -Os
     --debug|-g|--backtrace --backend-mode <mode> --profile-allocations
     --extra-tli <file> -o <file> --pic --no-entry --emit-ir --emit-tli
     --dump-ir --verify-ir --trace-passes "
    (tli_cli.tli-sysroot-cli-options)))

(define (compile-cli-batch-options)
  (:cold) : String
  (str_cat.str-cat
    "--stdlib-root <dir> --max-errors <n> --cfg <name> --target <target> --opt-level <0|1|2|s> -Os
   --debug|-g|--backtrace --backend-mode <mode> --profile-allocations
   --extra-tli <file> -o --emit-ir --dump-ir --emit-tli --pic --no-entry --verify-ir
   --prefix-cache-stats --windows-coff-plan "
    (tli_cli.tli-sysroot-cli-options)))

;; Choose the same option table as dispatch, allowing a leading format pair
;; before the source or --batch. The optional dump point and the COFF plan
;; operand are consumed by the parser and cannot spell --message-format.
(define (compile-message-cli-options)
  (:cold) : String
  (let
    [mode-index : i64
      (if (string.eq (io.arg 2) "--message-format")
        4
        2)]
    (if (and
      (< mode-index (io.arg-count))
      (string.eq (io.arg mode-index) "--batch"))
      (compile-cli-batch-options)
      (compile-cli-file-options))))

(define (compile-cli-config-from
  [input-idx : i64]
  [args : cli_option.CliArgs]
  [request : (&mut CompileCliRequest)])
  (:cold) : ResultCompileCliConfig
  (cond
    [(>= input-idx args.count) (Err "compile: expected source path")]
    [(cli_option.cli-flag? (cli_option.cli-args-at (& args) input-idx))
      (Err "compile: expected source path before flags")]
    [else
      (set! args.specs (compile-cli-file-options))
      (set! args.next (+ input-idx 1))
      (let
        [input-path : String (cli_option.cli-args-at (& args) input-idx)]
        [options : cli_option.CliCompileOptions
          (cli_option.cli-compile-options-with-paths
            (cli_option.clone-compiler-invocation-paths (& request.paths)))]
        [output-path : String
          (compile-cli-default-output (string.copy (& input-path)))]
        [has-output : bool false]
        [emit-ir : bool false]
        [emit-tli : bool false]
        [pic : bool false]
        (while (cli_option.cli-args-next! (&mut args))
          (unless
            (compile-cli-common-option! (&mut options) (&mut args) request)
            (cond
              [(string.eq args.name "-o")
                (if has-output
                  (cli_option.cli-args-fail!
                    (&mut args)
                    "compile: -o was provided more than once")
                  (begin
                    (set! output-path (cli_option.cli-args-value (& args)))
                    (set! has-output true)))]
              [(string.eq args.name "--pic") (set! pic true)]
              [(string.eq args.name "--no-entry")
                (compile-cli-no-entry-option! (&mut args) request)]
              [(and
                  emit-ir
                  (or
                    (string.eq args.name "--emit-ir")
                    (string.eq args.name "--dump-ir")))
                (cli_option.cli-args-fail!
                  (&mut args)
                  "compile: IR output was requested more than once")]
              [(string.eq args.name "--emit-ir") (set! emit-ir true)]
              [(string.eq args.name "--emit-tli")
                (if emit-tli
                  (cli_option.cli-args-fail!
                    (&mut args)
                    "compile: --emit-tli was provided more than once")
                  (set! emit-tli true))]
              [(string.eq args.name "--dump-ir")
                (compile-cli-dump-ir-option! (&mut args) request)
                (set! emit-ir true)]
              [(string.eq args.name "--trace-passes")
                (if request.trace-passes
                  (cli_option.cli-args-fail!
                    (&mut args)
                    "compile: --trace-passes was provided more than once")
                  (set! request.trace-passes true))]
              [else (compile-cli-unknown-argument! (&mut args))])))
        (cli_option.cli-option-validate-target-cfg!
          (&mut args)
          (& options)
          true)
        (set! request.paths.max-errors options.paths.max-errors)
        (compiler_driver_core.compiler-driver-use-error-limit!
          options.paths.max-errors)
        (let
          [resolved : compiler_load.ResolvedCompilerConfig
            (compiler_load.compiler-resolve-source-config (& options))]
          [values : compiler_load.ResolvedCompilerValues resolved.values]
          (unless args.failed (set! request.paths.debug-info values.debug))
          ;; The session retains each root's CLI spelling for the sources it
          ;; finds there (compiler-load-root-source-path).
          (set!
            request.paths.stdlib-root-spellings
            (cli_svec.clone-vec (& options.paths.stdlib-root-spellings)))
          (cond
            [args.failed (Err args.error)]
            [(and emit-tli emit-ir)
              (Err
                "compile: --emit-tli cannot be combined with --emit-ir or --dump-ir")]
            [(and emit-tli pic)
              (Err "compile: --emit-tli cannot be combined with --pic")]
            [(and emit-tli request.no-entry)
              (Err "compile: --emit-tli cannot be combined with --no-entry")]
            [(and emit-ir pic)
              (Err "compile: --pic cannot be combined with --emit-ir")]
            [(and request.no-entry pic)
              (Err
                "compile: --no-entry cannot be combined with --pic, whose assembly never has an entry")]
            [(and request.no-entry emit-ir)
              (Err
                "compile: --no-entry selects assembly output and cannot be combined with --emit-ir or --dump-ir")]
            [emit-tli
              (ResultCompileCliConfig.EmitTli
                (CompileCliEmitTliConfig
                  (string.copy (& input-path))
                  (if has-output
                    output-path
                    (compile-cli-default-tli-output input-path))
                  (build_run_core.source-tool-backend-target values.target)
                  resolved.stdlib-bindings
                  values.cfgs))]
            [else
              (Ok
                (CompileCliConfig.Config
                  (string.copy (& input-path))
                  (if (and emit-ir (not has-output))
                    (compile-cli-default-ir-output input-path)
                    output-path)
                  emit-ir
                  pic
                  options.has-target
                  (build_run_core.source-tool-backend-target values.target)
                  resolved.stdlib-bindings
                  values.cfgs
                  (build_run_core.source-tool-backend-mode values.backend-mode)
                  values.opt-level))])))]))

(define (compile-cli-batch-config-from
  [batch-path-idx : i64]
  [args : cli_option.CliArgs]
  [request : (&mut CompileCliRequest)])
  (:cold) : ResultCompileCliBatchConfig
  (if (or
    (>= batch-path-idx args.count)
    (cli_option.cli-flag? (cli_option.cli-args-at (& args) batch-path-idx)))
    (Err "compile: --batch requires a list file")
    (let
      [_ : unit
        (begin
          (set! args.specs (compile-cli-batch-options))
          (set! args.next (+ batch-path-idx 1)))]
      [batch-path : String (cli_option.cli-args-at (& args) batch-path-idx)]
      [options : cli_option.CliCompileOptions
        (cli_option.cli-compile-options-with-paths
          (cli_option.clone-compiler-invocation-paths (& request.paths)))]
      [emit-ir : bool false]
      [has-windows-coff-plan : bool false]
      [windows-coff-plan-path : String ""]
      (while (cli_option.cli-args-next! (&mut args))
        (unless
          (compile-cli-common-option! (&mut options) (&mut args) request)
          (cond
            [(string.eq args.name "-o")
              (cli_option.cli-args-fail!
                (&mut args)
                "compile: --batch reads output paths from the batch file")]
            [(or
                (string.eq args.name "--emit-ir")
                (string.eq args.name "--dump-ir"))
              (if emit-ir
                (cli_option.cli-args-fail!
                  (&mut args)
                  "compile: IR output was requested more than once")
                (begin
                  (when
                    (string.eq args.name "--dump-ir")
                    (compile-cli-dump-ir-option! (&mut args) request))
                  (set! emit-ir true)))]
            [(string.eq args.name "--emit-tli")
              (cli_option.cli-args-fail!
                (&mut args)
                "compile: --batch does not support --emit-tli")]
            [(string.eq args.name "--pic")
              (cli_option.cli-args-fail!
                (&mut args)
                "compile: --batch does not support --pic")]
            [(string.eq args.name "--no-entry")
              (compile-cli-no-entry-option! (&mut args) request)]
            [(string.eq args.name "--prefix-cache-stats")
              (set! request.prefix-cache-stats true)]
            ;; The result path is taken by hand: a duplicate is reported
            ;; before a missing path, and a flag is no path.
            [(string.eq args.name "--windows-coff-plan")
              (cond
                [has-windows-coff-plan
                  (cli_option.cli-args-fail!
                    (&mut args)
                    "compile: --windows-coff-plan was provided more than once")]
                [(or
                    (>= args.next args.count)
                    (cli_option.cli-flag?
                      (cli_option.cli-args-at (& args) args.next)))
                  (cli_option.cli-args-fail!
                    (&mut args)
                    "compile: --windows-coff-plan requires a result path")]
                [else
                  (set!
                    windows-coff-plan-path
                    (cli_option.cli-args-at (& args) args.next))
                  (set! has-windows-coff-plan true)
                  (+= args.next 1)])]
            [else (compile-cli-unknown-argument! (&mut args))])))
      (cli_option.cli-option-validate-target-cfg! (&mut args) (& options) true)
      (set! request.paths.max-errors options.paths.max-errors)
      (compiler_driver_core.compiler-driver-use-error-limit!
        options.paths.max-errors)
      (let
        [resolved : compiler_load.ResolvedCompilerConfig
          (compiler_load.compiler-resolve-source-config (& options))]
        [values : compiler_load.ResolvedCompilerValues resolved.values]
        (unless args.failed (set! request.paths.debug-info values.debug))
        ;; The session retains each root's CLI spelling for the sources it
        ;; finds there (compiler-load-root-source-path).
        (set!
          request.paths.stdlib-root-spellings
          (cli_svec.clone-vec (& options.paths.stdlib-root-spellings)))
        (cond
          [args.failed (Err args.error)]
          [(and request.no-entry emit-ir)
            (Err
              "compile: --no-entry selects assembly output and cannot be combined with --emit-ir or --dump-ir")]
          [(and has-windows-coff-plan emit-ir)
            (Err
              "compile: --windows-coff-plan cannot be combined with --emit-ir")]
          [(and
              has-windows-coff-plan
              (or
                (not options.has-target)
                (not
                  (be_facts.compiler-backend-target-windows?
                    (build_run_core.source-tool-backend-target values.target)))))
            (Err
              "compile: --windows-coff-plan requires --target windows-x86_64")]
          [(and
              has-windows-coff-plan
              (string.eq batch-path windows-coff-plan-path))
            (Err
              "compile: --windows-coff-plan result path must differ from the batch input")]
          [else
            (Ok
              (CompileCliBatchConfig.Config
                batch-path
                emit-ir
                options.has-target
                (build_run_core.source-tool-backend-target values.target)
                resolved.stdlib-bindings
                values.cfgs
                (build_run_core.source-tool-backend-mode values.backend-mode)
                values.opt-level
                has-windows-coff-plan
                windows-coff-plan-path))])))))

;; `compile-cli-run` serves only `typelisp compile`.
(define (compile-cli-dispatch
  [args : cli_option.CliArgs]
  [request : (&mut CompileCliRequest)])
  (:cold) : CompileCliAction
  (if (and
    (> args.count 2)
    (string.eq (cli_option.cli-args-at (& args) 2) "--batch"))
    (match (compile-cli-batch-config-from 3 args request)
      [(Ok config) (Batch config)]
      [(Err message) (Error message)])
    (match (compile-cli-config-from 2 args request)
      [(Ok config) (Run config)]
      [(EmitTli config) (CompileCliAction.EmitTli config)]
      [(Err message) (Error message)])))

(define (compile-cli-print-ir-verification-error [message : String])
  (:cold) : unit
  (events.report-error
    (str_cat.str-cat "compile: IR verification failed: " message "\n")))

(define (compile-cli-reject-result-on-ir-verification
  [result : compiler_driver_core.ResultCompilerDriver]
  [message : String])
  (:cold) : i64
  (match result
    [(Ok _ advisories)
      (compiler_driver_core.compiler-driver-print-advisories (& advisories))]
    [(Err diag advisories)
      (compiler_driver_core.compiler-driver-print-advisories (& advisories))
      (compiler_driver_core.compiler-driver-emit-diagnostic!
        (& (__tl-box-place diag)))])
  (compile-cli-print-ir-verification-error message)
  1)

(define (compile-cli-reject-buffer-result-on-ir-verification
  [result : compiler_driver_core.ResultCompilerDriverBuffer]
  [message : String])
  (:cold) : i64
  (match result
    [(Ok _ advisories)
      (compiler_driver_core.compiler-driver-print-advisories (& advisories))]
    [(Err diag advisories)
      (compiler_driver_core.compiler-driver-print-advisories (& advisories))
      (compiler_driver_core.compiler-driver-emit-diagnostic!
        (& (__tl-box-place diag)))])
  (compile-cli-print-ir-verification-error message)
  1)

(define (compile-cli-reject-pic-result-on-ir-verification
  [result : compiler_driver_core.ResultCompilerDriverPic]
  [message : String])
  (:cold) : i64
  (match result
    [(Ok _ advisories)
      (compiler_driver_core.compiler-driver-print-advisories (& advisories))]
    [(Err diag advisories)
      (compiler_driver_core.compiler-driver-print-advisories (& advisories))
      (compiler_driver_core.compiler-driver-emit-diagnostic!
        (& (__tl-box-place diag)))])
  (compile-cli-print-ir-verification-error message)
  1)

(define (compile-cli-write-result-with-ir-verification
  [state : (& compiler_driver_core.CompilerDriverState)]
  [result : compiler_driver_core.ResultCompilerDriver]
  [output-path : String]
  [target : be_state.CompilerBackendTarget])
  (:cold) : i64
  (let
    [message : String (opt.compiler-opt-debug-verification-error)]
    (if (> (string.string-length message) 0)
      (compile-cli-reject-result-on-ir-verification result message)
      (compiler_driver_core.compiler-driver-write-result
        (compiler_driver_core.compiler-driver-state-profile state)
        result
        target
        output-path))))

(define (compile-cli-write-buffer-result-with-ir-verification
  [state : (& compiler_driver_core.CompilerDriverState)]
  [result : compiler_driver_core.ResultCompilerDriverBuffer]
  [output-path : String]
  [target : be_state.CompilerBackendTarget])
  (:cold) : i64
  (let
    [message : String (opt.compiler-opt-debug-verification-error)]
    (if (> (string.string-length message) 0)
      (compile-cli-reject-buffer-result-on-ir-verification result message)
      (compiler_driver_core.compiler-driver-write-buffer-result
        (compiler_driver_core.compiler-driver-state-profile state)
        (compiler_driver_core.compiler-driver-state-typecheck state)
        result
        target
        output-path
        (compiler_driver_core.compiler-driver-state-owned-lower-state state)))))

(define (compile-cli-write-pic-result-with-ir-verification
  [state : (& compiler_driver_core.CompilerDriverState)]
  [result : compiler_driver_core.ResultCompilerDriverPic]
  [output-path : String]
  [target : be_state.CompilerBackendTarget])
  (:cold) : i64
  (let
    [message : String (opt.compiler-opt-debug-verification-error)]
    (if (> (string.string-length message) 0)
      (compile-cli-reject-pic-result-on-ir-verification result message)
      (compiler_driver_core.compiler-driver-write-pic-result
        (compiler_driver_core.compiler-driver-state-profile state)
        result
        target
        output-path))))

;; Whether this `compile` asks for the Linux shared-object code model
;; (#8257). The cdylib target (#7481) will select it; until then this variable
;; is the test hook scripts/verify-linux-shared-object-code-model.sh drives it
;; with.
(define (compile-cli-shared-object-env-name)
  (:cold) : String
  "TYPELISP_BACKEND_CODE_MODEL")

(define (compile-cli-shared-object-requested?)
  (:cold) : bool
  (match (env.get (& (compile-cli-shared-object-env-name)))
    [(EnvSomeString value) (string.eq value "shared-object")]
    [(EnvNoString) false]))

(define (compile-cli-run-compile-file
  [state : (& compiler_driver_core.CompilerDriverState)]
  [input-path : String]
  [output-path : String]
  [emit-ir : bool]
  [pic : bool]
  ;; lint-allow: unused-variable
  [has-target : bool]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [cfgs : (& cfgs cli_svec.Vec)]
  [backend-mode : be_state.CompilerBackendMode]
  [opt-level : i64]
  [inline-preflight : bool]
  [request : (& CompileCliRequest)])
  (:cold) : i64
  (begin
    ;; Doctest and inline preflight still enter the standalone compiler-check
    ;; call graph before this job's state-aware reset. Make that residual
    ;; compatibility boundary explicit instead of relying on the previous
    ;; batch entry's cleanup to leave these globals installed.
    ;; A fresh state must advance its generation before installation: otherwise
    ;; process-level parser caches from CLI startup can mistake generation zero
    ;; for their owner and reuse ids from the bootstrap compatibility table.
    (if (=
      (compiler_driver_core.compiler-driver-state-intern-generation state)
      0)
      (let
        [cells : (__tl_dyn-array ci.InternCompatState)
          (compiler_driver_core.compiler-driver-state-intern-cells state)]
        (ci.intern-compat-state-reset! (&mut (array-ref cells 0))))
      unit)
    (compiler_driver_core.compiler-driver-state-install-pools! state)
    (compiler_driver_core.compiler-driver-state-install-interns! state)
    (cfg
      compile-startup-profile
      (startup_profile.compiler-startup-profile-mark-preflight-begin!)
      unit)
    (let
      [doctest-status : i64
        (doc_test.doc-test-typecheck-file-status
          (owned_view.compiler-owned-shared-view input-path)
          (owned_view.compiler-owned-shared-view stdlib-roots)
          target
          cfgs)]
      (if (= doctest-status 0)
        (let
          ;; The target cfgs (and their builtin-id table) are built only for
          ;; a file with inline tests to check.
          [inline-test-status : i64
            (if (and
              inline-preflight
              (test_cli_core.tltest-readable-source-has-inline-tests?
                (& input-path)))
              (test_cli_core.tltest-inline-typecheck-file-with-cfg
                (owned_view.compiler-owned-shared-view input-path)
                (owned_view.compiler-owned-shared-view stdlib-roots)
                (compiler_driver_core.compiler-driver-fresh-inline-test-cfgs
                  target
                  cfgs)
                "typecheck-prefix-inline-compile")
              0)]
          [_preflight-end : unit
            (cfg
              compile-startup-profile
              (startup_profile.compiler-startup-profile-mark-preflight-end!)
              unit)]
          (if (= inline-test-status 0)
            (begin
              (compiler_driver_core.compiler-driver-state-reset-file-state!
                state)
              (lower.compiler-lower-state-debug-verify-set!
                (compiler_driver_core.compiler-driver-state-owned-lower-state
                  state)
                request.verify-ir)
              (tc_core.tc-job-state-set-verify-ir!
                (compiler_driver_core.compiler-driver-state-typecheck state)
                request.verify-ir)
              (be_state.compiler-backend-state-set-shared-object-code-model!
                (compiler_driver_core.compiler-driver-state-backend state)
                request.shared-object)
              (let
                [previous-debug : opt.CompilerOptDebugScope
                  (opt.compiler-opt-debug-enter!
                    (compiler_driver_core.compiler-driver-state-entry-structural-session
                      state)
                    request.trace-passes
                    (string.copy (& request.dump-ir-pass))
                    request.verify-ir)]
                [intern-cells : (__tl_dyn-array ci.InternCompatState)
                  (compiler_driver_core.compiler-driver-state-intern-cells
                    state)]
                [emit-cfgs : sym_i64_env.SymI64Env
                  (target_cfg.compiler-target-user-cfgs-with-intern-state
                    cfgs
                    (&mut (array-ref intern-cells 0)))]
                [_file-state-reset-end : unit
                  (cfg
                    compile-startup-profile
                    (startup_profile.compiler-startup-profile-mark-file-state-reset-end!)
                    unit)]
                [status : i64
                  (begin
                    (cfg
                      compile-startup-profile
                      (startup_profile.compiler-startup-profile-mark-compile-driver-start!)
                      unit)
                    (compiler_driver_core.compiler-driver-profile-total
                      (compiler_driver_core.compiler-driver-state-profile state)
                      (if emit-ir
                        (compile-cli-write-result-with-ir-verification
                          state
                          (if request.dump-ir
                            (compiler_driver_core.compiler-driver-state-emit-ir-text-file-with-target-roots-level-mode-and-cfg
                              state
                              input-path
                              target
                              stdlib-roots
                              opt-level
                              backend-mode
                              emit-cfgs
                              (string.copy (& request.dump-ir-pass)))
                            (compiler_driver_core.compiler-driver-state-emit-ir-summary-file-with-target-roots-level-mode-and-cfg
                              state
                              input-path
                              target
                              stdlib-roots
                              opt-level
                              backend-mode
                              emit-cfgs))
                          output-path
                          target)
                        (if pic
                          (compile-cli-write-pic-result-with-ir-verification
                            state
                            (compiler_driver_core.compiler-driver-state-emit-file-pic-with-target-roots-level-mode-and-cfg
                              state
                              input-path
                              target
                              true
                              stdlib-roots
                              opt-level
                              backend-mode
                              emit-cfgs)
                            output-path
                            target)
                          (compile-cli-write-buffer-result-with-ir-verification
                            state
                            (compiler_driver_core.compiler-driver-state-emit-file-buffer-with-target-roots-level-mode-and-cfg
                              state
                              input-path
                              target
                              true
                              stdlib-roots
                              opt-level
                              backend-mode
                              emit-cfgs
                              (not request.no-entry))
                            output-path
                            target)))))]
                (opt.compiler-opt-debug-leave! previous-debug)
                (compiler_driver_core.compiler-driver-state-capture-session-floors!
                  state)
                status))
            inline-test-status))
        (begin
          (cfg
            compile-startup-profile
            (startup_profile.compiler-startup-profile-mark-preflight-end!)
            unit)
          doctest-status)))))

(define (compile-cli-reject-windows-batch-artifact-on-ir-verification
  [result : compiler_windows_coff_core.ResultCompilerWindowsBatchArtifact]
  [message : String])
  (:cold) : ResultCompileCliWindowsBatchEntry
  (match result
    [(or (CoffObject _ advisories) (Assembly _ _ advisories))
      (compiler_driver_core.compiler-driver-print-advisories (& advisories))]
    [(Err diag advisories)
      (compiler_driver_core.compiler-driver-print-advisories (& advisories))
      (compiler_driver_core.compiler-driver-emit-diagnostic!
        (& (__tl-box-place diag)))])
  (compile-cli-print-ir-verification-error message)
  (Err 1))

(define (compile-cli-write-windows-batch-artifact
  [_state : (& compiler_driver_core.CompilerDriverState)]
  [result : compiler_windows_coff_core.ResultCompilerWindowsBatchArtifact]
  [object-path : String]
  [assembly-path : String])
  (:cold) : ResultCompileCliWindowsBatchEntry
  (if (> (string.string-length (opt.compiler-opt-debug-verification-error)) 0)
    (compile-cli-reject-windows-batch-artifact-on-ir-verification
      result
      (opt.compiler-opt-debug-verification-error))
    (match result
      [(CoffObject object advisories)
        (let
          [write-status : i64
            (begin
              (compiler_driver_core.compiler-driver-print-advisories
                (& advisories))
              (cfg
                compile-profile
                (compiler_driver_core.compiler-driver-profile-start-phase
                  (compiler_driver_core.compiler-driver-state-profile _state)))
              (match (io.try-write-file
                (& object-path)
                (byte_buf.str-as-bytes (& object)))
                [(OkIoUnit) 0]
                [(ErrIoUnit error)
                  (cdiag.compiler-diagnostic-report-tool-error
                    (ToolWrite)
                    (& object-path)
                    (&
                      (str_cat.str-cat
                        "compile: cannot write "
                        (string.copy (& object-path))
                        ": "
                        (io.error-message error)
                        "\n")))
                  1]))]
          (begin
            (cfg
              compile-profile
              (compiler_driver_core.compiler-driver-profile-finish-phase
                (compiler_driver_core.compiler-driver-state-profile _state)
                "write"))
            (compiler_driver_core.compiler-driver-allocation-profile-snapshot-for-job!
              (compiler_driver_core.compiler-driver-state-typecheck _state)
              "write"
              (compiler_driver_core.compiler-driver-state-owned-lower-state
                _state))
            (if (= write-status 0)
              (begin
                (compiler_driver_core.compiler-driver-report-compile-written
                  (be_state.CompilerBackendTarget.Windows)
                  "object"
                  (& object-path))
                (Ok "coff-object" object-path "none"))
              (Err write-status))))]
      [(Assembly asm category advisories)
        (let
          [write-status : i64
            (begin
              (compiler_driver_core.compiler-driver-print-advisories
                (& advisories))
              (cfg
                compile-profile
                (compiler_driver_core.compiler-driver-profile-start-phase
                  (compiler_driver_core.compiler-driver-state-profile _state)))
              (compiler_driver_core.compiler-driver-write-text-buf
                (& assembly-path)
                asm))]
          (begin
            (cfg
              compile-profile
              (compiler_driver_core.compiler-driver-profile-finish-phase
                (compiler_driver_core.compiler-driver-state-profile _state)
                "write"))
            (compiler_driver_core.compiler-driver-allocation-profile-snapshot-for-job!
              (compiler_driver_core.compiler-driver-state-typecheck _state)
              "write"
              (compiler_driver_core.compiler-driver-state-owned-lower-state
                _state))
            (compiler_driver_core.compiler-driver-report-compile-text-write
              (be_state.CompilerBackendTarget.Windows)
              (& assembly-path)
              write-status)
            (if (= write-status 0)
              (Ok "assembly" assembly-path category)
              (Err write-status))))]
      [(Err diag advisories)
        (compiler_driver_core.compiler-driver-print-advisories (& advisories))
        (compiler_driver_core.compiler-driver-allocation-profile-snapshot-for-job!
          (compiler_driver_core.compiler-driver-state-typecheck _state)
          "write-error"
          (compiler_driver_core.compiler-driver-state-owned-lower-state _state))
        (compiler_driver_core.compiler-driver-report-source-diagnostic
          (deref diag))
        (Err 1)])))

(define (compile-cli-run-windows-batch-file
  [state : (& compiler_driver_core.CompilerDriverState)]
  [input-path : String]
  [object-path : String]
  [assembly-path : String]
  [force-assembly : bool]
  [stdlib-roots : cli_svec.Vec]
  [cfgs : (& cfgs cli_svec.Vec)]
  [backend-mode : be_state.CompilerBackendMode]
  [opt-level : i64]
  [request : (& CompileCliRequest)])
  (:cold) : ResultCompileCliWindowsBatchEntry
  (begin
    ;; Match the legacy batch entry lifecycle exactly through the one-lowering
    ;; driver boundary. The selected bytes are written before the caller tears
    ;; down this entry's scratch arena.
    (if (=
      (compiler_driver_core.compiler-driver-state-intern-generation state)
      0)
      (let
        [cells : (__tl_dyn-array ci.InternCompatState)
          (compiler_driver_core.compiler-driver-state-intern-cells state)]
        (ci.intern-compat-state-reset! (&mut (array-ref cells 0))))
      unit)
    (compiler_driver_core.compiler-driver-state-install-pools! state)
    (compiler_driver_core.compiler-driver-state-install-interns! state)
    (cfg
      compile-startup-profile
      (startup_profile.compiler-startup-profile-mark-preflight-begin!)
      unit)
    (let
      [doctest-status : i64
        (doc_test.doc-test-typecheck-file-status
          (owned_view.compiler-owned-shared-view input-path)
          (owned_view.compiler-owned-shared-view stdlib-roots)
          be_state.CompilerBackendTarget.Windows
          cfgs)]
      (if (= doctest-status 0)
        (begin
          (cfg
            compile-startup-profile
            (startup_profile.compiler-startup-profile-mark-preflight-end!)
            unit)
          (compiler_driver_core.compiler-driver-state-reset-file-state! state)
          (lower.compiler-lower-state-debug-verify-set!
            (compiler_driver_core.compiler-driver-state-owned-lower-state state)
            request.verify-ir)
          (tc_core.tc-job-state-set-verify-ir!
            (compiler_driver_core.compiler-driver-state-typecheck state)
            request.verify-ir)
          (let
            [previous-debug : opt.CompilerOptDebugScope
              (opt.compiler-opt-debug-enter!
                (compiler_driver_core.compiler-driver-state-entry-structural-session
                  state)
                request.trace-passes
                (string.copy (& request.dump-ir-pass))
                request.verify-ir)]
            [intern-cells : (__tl_dyn-array ci.InternCompatState)
              (compiler_driver_core.compiler-driver-state-intern-cells state)]
            [emit-cfgs : sym_i64_env.SymI64Env
              (target_cfg.compiler-target-user-cfgs-with-intern-state
                cfgs
                (&mut (array-ref intern-cells 0)))]
            [_file-state-reset-end : unit
              (cfg
                compile-startup-profile
                (startup_profile.compiler-startup-profile-mark-file-state-reset-end!)
                unit)]
            [result : ResultCompileCliWindowsBatchEntry
              (begin
                (cfg
                  compile-startup-profile
                  (startup_profile.compiler-startup-profile-mark-compile-driver-start!)
                  unit)
                (compiler_driver_core.compiler-driver-profile-total
                  (compiler_driver_core.compiler-driver-state-profile state)
                  (compile-cli-write-windows-batch-artifact
                    state
                    (compiler_windows_coff_core.compiler-windows-batch-state-emit-file
                      state
                      input-path
                      stdlib-roots
                      opt-level
                      backend-mode
                      emit-cfgs
                      (not request.no-entry)
                      force-assembly)
                    object-path
                    assembly-path)))]
            (opt.compiler-opt-debug-leave! previous-debug)
            (compiler_driver_core.compiler-driver-state-capture-session-floors!
              state)
            result))
        (begin
          (cfg
            compile-startup-profile
            (startup_profile.compiler-startup-profile-mark-preflight-end!)
            unit)
          (Err doctest-status))))))

(define (compile-cli-run-batch-inline-tests-from
  [entries : (& entries cli_svec.Vec)]
  [index : i64]
  [stride : i64]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [cfgs : (& cfgs cli_svec.Vec)]
  [ran-preflight : bool])
  (:cold) : i64
  (if (>= index (cli_svec.len entries))
    (if ran-preflight
      (begin
        ;; Detach the final preflight's loaded AST before its scratch owner is
        ;; gone and before the separate batch driver state is installed.
        (test_cli_core.tltest-inline-clear-load-only-caches!)
        (compiler_driver_core.compiler-driver-reset-file-state!)
        0)
      0)
    (let
      [input-path : String (cli_svec.get entries index "")]
      [has-inline-tests
        : bool
        ;; The predicate reads the whole source. Keep that transient buffer in
        ;; the same per-source lifetime as the optional inline typecheck instead
        ;; of retaining every manifest source in the batch caller arena.
        (with-scratch
          (test_cli_core.tltest-readable-source-has-inline-tests?
            (& input-path)))]
      [status
        : i64
        ;; Match package inline preflight isolation: each source owns a
        ;; destroyable scratch chain and starts from a full file reset. Rebuild
        ;; cfg ids inside that reset because intern generations are per entry.
        (if has-inline-tests
          (with-scratch
            (test_cli_core.tltest-inline-clear-load-only-caches!)
            (unsafe
              ;; unsafe: installs the global load session; replaced before this arena ends
              (compiler_driver_core.compiler-driver-reset-file-state!))
            (unsafe
              ;; unsafe: interned names live in the persistent intern arena, not this one
              (test_cli_core.tltest-inline-typecheck-file-with-cfg
                (owned_view.compiler-owned-shared-view input-path)
                (owned_view.compiler-owned-shared-view stdlib-roots)
                (compiler_driver_core.compiler-driver-target-cfgs
                  target
                  (target_cfg.compiler-target-user-cfgs cfgs))
                "typecheck-prefix-inline-compile-batch")))
          0)]
      ;; `compiler-load-default-session-use!` copies the active session wrapper
      ;; into the current arena. The preflight reset therefore leaves that
      ;; wrapper scratch-owned even though its default session data is stable.
      ;; Reinstall it after `with-scratch` has restored the enclosing arena.
      [_restore-default-session : unit
        (if has-inline-tests
          (load.compiler-load-default-session-use!)
          unit)]
      [_clear-entry : unit
        (if has-inline-tests
          (test_cli_core.tltest-inline-clear-load-caches!)
          unit)]
      (if (= status 0)
        (compile-cli-run-batch-inline-tests-from
          entries
          (+ index stride)
          stride
          target
          stdlib-roots
          cfgs
          (or ran-preflight has-inline-tests))
        (begin
          (events.report-error
            (str_cat.str-cat "\ncompile: batch source failed: " input-path "\n"))
          (when
            (= stride 3)
            (let
              [object-path : String (cli_svec.get entries (+ index 2) "")]
              (unless
                (string.eq object-path "")
                (let
                  [_remove-status : i64
                    (compile-cli-batch-remove-object (& object-path))]
                  unit))))
          status)))))

(define (compile-cli-run-batch-inline-tests
  [entries : (& entries cli_svec.Vec)]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [cfgs : (& cfgs cli_svec.Vec)])
  (:cold) : i64
  (compile-cli-run-batch-inline-tests-from
    (& entries)
    0
    3
    target
    stdlib-roots
    cfgs
    false))

(define (compile-cli-run-windows-batch-inline-tests
  [entries : (& entries cli_svec.Vec)]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [cfgs : (& cfgs cli_svec.Vec)])
  (:cold) : i64
  (compile-cli-run-batch-inline-tests-from
    (& entries)
    0
    4
    target
    stdlib-roots
    cfgs
    false))

(define (compile-cli-batch-find-separator
  [text : (& text str)]
  [start : i64]
  [end : i64])
  (:cold) : i64
  (let
    [i : i64 start]
    [found : i64 -1]
    (while (and (= found -1) (< i end))
      (if (= (string.string-ref text i) '|')
        (set! found i)
        (+= i 1)))
    found))

(define (compile-cli-batch-line-error [line : i64] [message : String])
  (:cold) : i64
  (events.report-error
    (str_cat.str-cat
      "compile: malformed --batch line "
      (string.int->string line)
      ": "
      message
      "\n"))
  1)

(define (compile-cli-batch-parse-entries-into!
  [text : (& text str)]
  [start : i64]
  [line : i64]
  [n : i64]
  [entries : (&mut entries cli_svec.Vec)])
  (:cold) : i64
  (if (>= start n)
    0
    (let
      [line-end : i64 (source_text.line-end text start)]
      [next-start : i64 (source_text.next-line-start text line-end)]
      (unless
        (= start line-end)
        (let
          [sep : i64 (compile-cli-batch-find-separator text start line-end)]
          ;; Host I/O treats a NUL as the end of a path. Reject it before
          ;; validation can give two spellings of that path different keys.
          (when
            (>=
              (string.index-of-byte
                (string.substring-view text start (- line-end start))
                0
                (cast 0 : u8))
              0)
            (return (compile-cli-batch-line-error line "NUL in path")))
          (when
            (< sep 0)
            (return
              (compile-cli-batch-line-error
                line
                "expected input|output or input|object|assembly")))
          (let
            [field-start : i64 (+ sep 1)]
            [object-end : i64
              (compile-cli-batch-find-separator text field-start line-end)]
            [has-object : bool (>= object-end 0)]
            [output-start : i64
              (if has-object
                (+ object-end 1)
                field-start)]
            (cond
              [(= start sep)
                (return
                  (compile-cli-batch-line-error line "missing input path"))]
              [(= field-start object-end)
                (return
                  (compile-cli-batch-line-error line "missing object path"))]
              [(= output-start line-end)
                (return
                  (compile-cli-batch-line-error line "missing output path"))]
              [(>=
                  (compile-cli-batch-find-separator text output-start line-end)
                  0)
                (return (compile-cli-batch-line-error line "too many fields"))]
              [else unit])
            (cli_svec.push-ref!
              entries
              (string.substring text start (- sep start)))
            (cli_svec.push-ref!
              entries
              (string.substring text output-start (- line-end output-start)))
            (cli_svec.push-ref!
              entries
              (if has-object
                (string.substring text field-start (- object-end field-start))
                "")))))
      (compile-cli-batch-parse-entries-into!
        text
        next-start
        (+ line 1)
        n
        entries))))

(define (compile-cli-batch-parse-entries-from
  [text : (& text str)]
  [start : i64]
  [line : i64]
  [n : i64])
  (:cold) : ResultCompileCliBatchEntryList
  (let
    [entries : cli_svec.Vec (cli_svec.new)]
    [status : i64
      (compile-cli-batch-parse-entries-into! text start line n (&mut entries))]
    (if (= status 0)
      (Ok entries)
      (Err status))))

;; Existing files may have several names. For a destination that has yet to
;; be created, identify its directory so symlinked parents also share a key.
(define (compile-cli-batch-path-key [path : (& str)] [cwd : (& str)])
  (:cold) : String
  (match (fs.file-identity path)
    [(OkFsFileIdentity identity)
      (str_cat.str-cat
        "file:"
        (string.int->string (cast identity.device : i64))
        ":"
        (string.int->string (cast identity.file : i64)))]
    [_
      ;; An unresolved symlink could alias another output that has yet to be
      ;; written. An empty key marks paths whose ownership cannot be checked.
      (match (fs.try-file-kind-no-follow path)
        [(OkFsFileKind (FsFileOther)) (return "")]
        [_ unit])
      (match (fs.file-identity (& (fs.dirname path)))
        [(OkFsFileIdentity parent)
          (str_cat.str-cat
            "dir:"
            (string.int->string (cast parent.device : i64))
            ":"
            (string.int->string (cast parent.file : i64))
            ":"
            (fs.basename path))]
        [_ (cli_option.compiler-invocation-path path cwd)])]))

(define (compile-cli-batch-validate-object-path [path : (& str)])
  (:cold) : i64
  (match (fs.try-file-kind-no-follow path)
    [(OkFsFileKind (FsFileRegular)) 0]
    [(OkFsFileKind _)
      (events.report-error
        (str_cat.str-cat
          "compile: batch object path is not a regular file: "
          (string.copy path)
          "\n"))
      1]
    [_ 0]))

(define (compile-cli-batch-validate-entries
  [entries : (& cli_svec.Vec)]
  [manifest : (& str)]
  [cwd : (& str)]
  [emit-ir : bool]
  [target : be_state.CompilerBackendTarget])
  (:cold) : i64
  (with-scratch
    (let
      [paths : batch_paths.Map
        (batch_paths.with-capacity (cli_svec.len entries))]
      [index : i64 0]
      (batch_paths.insert-ref!
        (&mut paths)
        (compile-cli-batch-path-key manifest cwd)
        1)
      (while (< index (cli_svec.len entries))
        (let
          [input : String (cli_svec.get entries index "")]
          (batch_paths.insert-ref!
            (&mut paths)
            (compile-cli-batch-path-key (& input) cwd)
            1))
        (+= index 3))
      (set! index 0)
      (while (< index (cli_svec.len entries))
        (let
          [input : String (cli_svec.get entries index "")]
          [object : String (cli_svec.get entries (+ index 2) "")]
          (when
            (not (string.eq object ""))
            (cond
              [emit-ir
                (events.report-error
                  (str_cat.str-cat
                    "compile: batch object row cannot use --emit-ir or --dump-ir: "
                    input
                    "\n"))
                (return 1)]
              [(not (be_facts.compiler-backend-target-linux? target))
                (events.report-error
                  (str_cat.str-cat
                    "compile: batch object row requires a Linux target: "
                    input
                    "\n"))
                (return 1)]
              [else unit])
            (let
              [status : i64 (compile-cli-batch-validate-object-path (& object))]
              (when (not (= status 0)) (return status))))
          (for [slot (iterator.range (+ index 1) (+ index 3))]
            (let
              [output : String (cli_svec.get entries slot "")]
              (unless
                (string.eq output "")
                (let
                  [key : String (compile-cli-batch-path-key (& output) cwd)]
                  (when
                    (string.eq key "")
                    (events.report-error
                      (str_cat.str-cat
                        "compile: cannot resolve batch output path: "
                        output
                        "\n"))
                    (return 1))
                  (when
                    (batch_paths.contains-borrowed? (& paths) (& key))
                    (events.report-error
                      (str_cat.str-cat
                        "compile: batch output path collision: "
                        output
                        "\n"))
                    (return 1))
                  (batch_paths.insert-ref! (&mut paths) key 1))))))
        (+= index 3))
      0)))

(define (compile-cli-windows-batch-parse-entries-into!
  [text : (& text str)]
  [start : i64]
  [line : i64]
  [n : i64]
  [entries : (&mut entries cli_svec.Vec)])
  (:cold) : i64
  (if (>= start n)
    0
    (let
      [line-end : i64 (source_text.line-end text start)]
      [next-start : i64 (source_text.next-line-start text line-end)]
      (if (= start line-end)
        (compile-cli-windows-batch-parse-entries-into!
          text
          next-start
          (+ line 1)
          n
          entries)
        (let
          [input-sep : i64
            (compile-cli-batch-find-separator text start line-end)]
          (if (< input-sep 0)
            (compile-cli-batch-line-error
              line
              "expected input|object|assembly[|force-assembly]")
            (let
              [object-start : i64 (+ input-sep 1)]
              [object-sep : i64
                (compile-cli-batch-find-separator text object-start line-end)]
              (if (= start input-sep)
                (compile-cli-batch-line-error line "missing input path")
                (if (< object-sep 0)
                  (compile-cli-batch-line-error line "missing assembly path")
                  (let
                    [assembly-start : i64 (+ object-sep 1)]
                    [mode-sep : i64
                      (compile-cli-batch-find-separator
                        text
                        assembly-start
                        line-end)]
                    [assembly-end : i64
                      (if (< mode-sep 0)
                        line-end
                        mode-sep)]
                    (if (= object-start object-sep)
                      (compile-cli-batch-line-error line "missing object path")
                      (if (= assembly-start assembly-end)
                        (compile-cli-batch-line-error
                          line
                          "missing assembly path")
                        (let
                          [mode-start : i64
                            (if (< mode-sep 0)
                              line-end
                              (+ mode-sep 1))]
                          [extra-sep : i64
                            (if (< mode-sep 0)
                              -1
                              (compile-cli-batch-find-separator
                                text
                                mode-start
                                line-end))]
                          [mode : String
                            (if (< mode-sep 0)
                              "auto"
                              (string.substring
                                text
                                mode-start
                                (- line-end mode-start)))]
                          (if (>= extra-sep 0)
                            (compile-cli-batch-line-error
                              line
                              "too many fields")
                            (if (and
                              (>= mode-sep 0)
                              (not (string.eq mode "force-assembly")))
                              (compile-cli-batch-line-error
                                line
                                "mode must be force-assembly")
                              (let
                                [input-path : String
                                  (string.substring
                                    text
                                    start
                                    (- input-sep start))]
                                [object-path : String
                                  (string.substring
                                    text
                                    object-start
                                    (- object-sep object-start))]
                                [assembly-path : String
                                  (string.substring
                                    text
                                    assembly-start
                                    (- assembly-end assembly-start))]
                                (cli_svec.push-ref! entries input-path)
                                (cli_svec.push-ref! entries object-path)
                                (cli_svec.push-ref! entries assembly-path)
                                (cli_svec.push-ref! entries mode)
                                (compile-cli-windows-batch-parse-entries-into!
                                  text
                                  next-start
                                  (+ line 1)
                                  n
                                  entries)))))))))))))))))

(define (compile-cli-windows-batch-parse-entries-from
  [text : (& text str)]
  [start : i64]
  [line : i64]
  [n : i64])
  (:cold) : ResultCompileCliWindowsBatchEntryList
  (let
    [entries : cli_svec.Vec (cli_svec.new)]
    [status : i64
      (compile-cli-windows-batch-parse-entries-into!
        text
        start
        line
        n
        (&mut entries))]
    (if (= status 0)
      (Ok entries)
      (Err status))))

(define (compile-cli-batch-remove-object [path : (& str)])
  (:cold) : i64
  (let
    [status : i64 (compile-cli-batch-validate-object-path path)]
    (when (not (= status 0)) (return status)))
  (match (fs.try-remove-file-if-exists path)
    [(OkIoUnit) 0]
    [(ErrIoUnit error)
      (events.report-error
        (str_cat.str-cat
          "compile: cannot remove batch object "
          (string.copy path)
          ": "
          (io.error-message error)
          "\n"))
      1]))

(define (compile-cli-batch-assemble-object
  [target : be_state.CompilerBackendTarget]
  [assembly-path : (& str)]
  [object-path : (& str)])
  (:cold) : i64
  ;; Keep the verified assembly on failure, but remove a partial object write.
  (match (events.compiler-phase
    "assemble"
    assembly-path
    (build_run_core.source-tool-assemble
      target
      (string.copy assembly-path)
      (string.copy object-path)))
    [(Ok)
      (compiler_driver_core.compiler-driver-report-compile-written
        target
        "object"
        object-path)
      0]
    [(Err message)
      (events.report-error (str_cat.str-cat message "\n"))
      (compile-cli-batch-remove-object object-path)
      1]))

(define (compile-cli-run-batch-entries-from
  [state : (& compiler_driver_core.CompilerDriverState)]
  [entries : (& entries cli_svec.Vec)]
  [index : i64]
  [emit-ir : bool]
  [has-target : bool]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [cfgs : (& cfgs cli_svec.Vec)]
  [backend-mode : be_state.CompilerBackendMode]
  [opt-level : i64]
  [previous-compat-arena : i64]
  [request : (& CompileCliRequest)])
  (:cold) : i64
  (if (>= index (cli_svec.len entries))
    0
    (let
      ;; lint-allow: unused-variable
      [ordinal : i64 (/ index 3)]
      [_profile-start : unit
        (cfg
          compile-profile
          (compiler_driver_core.compiler-driver-batch-profile-start-entry!
            (compiler_driver_core.compiler-driver-state-profile state)
            ordinal)
          unit)]
      [input-path : String (cli_svec.get entries index "")]
      [output-path : String (cli_svec.get entries (+ index 1) "")]
      [object-path : String (cli_svec.get entries (+ index 2) "")]
      [has-object : bool (not (string.eq object-path ""))]
      ;; Each batch entry gets a destroyable scratch arena, not just a lexical
      ;; rewind region. Keep the exact scratch handle so cleanup does not
      ;; depend on which arena compiler driver internals leave active.
      [home : arena.Arena (arena.current)]
      ;; Compatibility globals rebuilt by post-emission resets must survive the
      ;; next entry's standalone preflight, but not the whole manifest. Rotate
      ;; a small owner after every entry instead of retaining those reset
      ;; aggregates in the process entry arena.
      [compat : arena.Arena (arena.make)]
      [scratch : arena.Arena (arena.make)]
      [compile-status : i64
        (begin
          (unsafe
            (arena.set! scratch))
          (let
            [remove-status : i64
              (if has-object
                (compile-cli-batch-remove-object (& object-path))
                0)]
            (if (= remove-status 0)
              (compile-cli-run-compile-file
                state
                (owned_view.compiler-owned-shared-view input-path)
                output-path
                emit-ir
                false
                has-target
                target
                (owned_view.compiler-owned-shared-view stdlib-roots)
                cfgs
                backend-mode
                opt-level
                false
                request)
              remove-status)))]
      [_profile-emit : unit
        (cfg
          compile-profile
          (compiler_driver_core.compiler-driver-batch-profile-mark!
            (compiler_driver_core.compiler-driver-state-profile state)
            ordinal
            "emit-complete")
          unit)]
      [status : i64
        (if (and (= compile-status 0) has-object)
          (compile-cli-batch-assemble-object
            target
            (& (cli_svec.get entries (+ index 1) ""))
            (& object-path))
          compile-status)]
      ;; Arena handles are stable roots across growth (#6285). Retire exactly
      ;; the scratch this entry created, never whichever owner the compile left
      ;; current: that may be a caller or process root holding retained driver
      ;; state (#9171).
      [scratch-end : i64 (arena.raw-handle scratch)]
      (begin
        (allocation_profile.compiler-allocation-profile-control!
          (compiler_driver_core.compiler-driver-state-allocation-profile state)
          2
          "batch-pre-release"
          "entry-scratch-saved"
          scratch-end)
        (allocation_profile.compiler-allocation-profile-control!
          (compiler_driver_core.compiler-driver-state-allocation-profile state)
          2
          "batch-pre-release"
          "compiler-entry"
          (allocation_profile.compiler-allocation-profile-entry-arena-handle
            (compiler_driver_core.compiler-driver-state-allocation-profile
              state)))
        (unsafe
          (arena.set! compat))
        ;; Clear compile state while the entry scratch arena is still mapped:
        ;; loader/typecheck caches may hold scratch-backed nodes until reset.
        (cfg
          compile-profile
          (compiler_driver_core.compiler-driver-state-release-file-state-profiled!
            state
            ordinal)
          (compiler_driver_core.compiler-driver-state-release-file-state! state))
        (allocation_profile.compiler-allocation-profile-control!
          (compiler_driver_core.compiler-driver-state-allocation-profile state)
          2
          "batch-post-release"
          "entry-scratch-saved"
          scratch-end)
        (compiler_driver_core.compiler-driver-restore-arena-owner-current!
          (arena.raw-handle home))
        (unsafe
          (arena.tl_arena_destroy scratch-end))
        ;; The next standalone preflight and the opt-in allocation profiler
        ;; still observe compatibility globals between batch entries. Install
        ;; the already-reset job context at that explicit boundary, after the
        ;; entry scratch owner has been destroyed.
        (compiler_driver_core.compiler-driver-state-install-pools! state)
        (compiler_driver_core.compiler-driver-state-install-interns! state)
        ;; The reset above has republished every compatibility aggregate into
        ;; `compat`; only now is the preceding entry's owner unreachable.
        (if (= previous-compat-arena 0)
          unit
          (unsafe
            (arena.tl_arena_destroy previous-compat-arena)))
        (compiler_driver_core.compiler-driver-allocation-profile-snapshot-for-job!
          (compiler_driver_core.compiler-driver-state-typecheck state)
          "batch-steady"
          (compiler_driver_core.compiler-driver-state-owned-lower-state state))
        (allocation_profile.compiler-allocation-profile-control!
          (compiler_driver_core.compiler-driver-state-allocation-profile state)
          2
          "batch-steady"
          "batch-compat-reset"
          (arena.raw-handle compat))
        (cfg
          compile-profile
          (compiler_driver_core.compiler-driver-batch-profile-mark!
            (compiler_driver_core.compiler-driver-state-profile state)
            ordinal
            "scratch-destroy-steady")
          unit)
        (if (= status 0)
          (compile-cli-run-batch-entries-from
            state
            entries
            (+ index 3)
            emit-ir
            has-target
            target
            stdlib-roots
            cfgs
            backend-mode
            opt-level
            (arena.raw-handle compat)
            request)
          (begin
            (events.report-error
              (str_cat.str-cat
                "\ncompile: batch source failed: "
                input-path
                "\n"))
            status))))))

;; Batch telemetry treats the live allocation count at entry 0 as the stable
;; process baseline. Fixed compiler tables remain lazy for ordinary one-shot
;; commands, but a batch will need these tables during its first entry and keep
;; them for every later entry. Materialize them once before the first measured
;; entry so that persistent compiler infrastructure is part of the batch
;; baseline instead of being misattributed as leaked entry state.
(define (compile-cli-batch-persistent-table-storage-ensure!
  [state : (& compiler_driver_core.CompilerDriverState)]
  [entry-count : i64])
  (:cold) : unit
  (let
    [backend-state : be_state.CompilerBackendState
      (compiler_driver_core.compiler-driver-state-backend state)]
    [typecheck-state : tc_core.TcJobState
      (compiler_driver_core.compiler-driver-state-typecheck state)]
    [macro-state : tc_core.TcMacroState
      (tc_core.tc-job-state-macro-state typecheck-state)]
    (be_state.compiler-backend-peephole-carry-safe-reset-with-backend-state!
      backend-state
      (be_state.compiler-backend-state-stream-state backend-state))
    (be_peephole.compiler-backend-peephole-owner-global-reset-with-backend-state!
      backend-state
      (be_state.compiler-backend-state-stream-state backend-state))
    (be_operand.compiler-backend-state-slot-frame-cache-storage-ensure!
      backend-state)
    (be_operand.compiler-backend-state-immediate-cache-storage-ensure!
      backend-state)
    (be_facts.compiler-backend-state-slot-cache-reset! backend-state)
    (tc_core.tc-type-needs-resolution-storage-ensure-for-job! typecheck-state)
    (tc_core.tc-agg-size-cache-storage-ensure-for-job! typecheck-state)
    (tc_core.tc-agg-align-cache-storage-ensure-for-job! typecheck-state)
    (tc_core.tc-agg-regwords-cache-storage-ensure-for-job! typecheck-state)
    (tc_core.tc-lazy-import-stub-storage-ensure-for-job! typecheck-state)
    (tc_core.tc-agg-layout-cache-table-storage-ensure-for-job! typecheck-state)
    (tc_core.tc-type-handle-cache-storage-ensure-for-job! typecheck-state)
    (tc_core.macro-unqualified-import-cache-storage-ensure! macro-state)
    (tc_core.macro-alias-cache-storage-ensure! macro-state)
    (lower.compiler-lower-function-memo-storage-ensure!
      (compiler_driver_core.compiler-driver-state-owned-lower-state state))
    ;; The decoded image is fixed batch infrastructure too. Initialize its
    ;; bytes before entry 0; admission and mapping still require each entry's
    ;; fresh source proofs.
    (when
      (> entry-count 1)
      (cfg
        embedded-stdlib-tlci
        (begin
          (embedded_tlci.compiler-embedded-stdlib-tlci-surface-bytes
            (compiler_driver_core.compiler-driver-state-surface-arena state))
          unit)
        unit))))

(define (compile-cli-run-batch-entries
  [state : (& compiler_driver_core.CompilerDriverState)]
  [entries : cli_svec.Vec]
  [emit-ir : bool]
  [has-target : bool]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [cfgs : cli_svec.Vec]
  [backend-mode : be_state.CompilerBackendMode]
  [opt-level : i64]
  [request : (& CompileCliRequest)])
  (:cold) : i64
  (compile-cli-batch-persistent-table-storage-ensure!
    state
    (/ (cli_svec.len (& entries)) 3))
  (when
    (and (not emit-ir) (not request.shared-object))
    (with-scratch
      (tli_cli.tli-batch-cache-warm-for-names!
        (& request.paths)
        (compiler_driver_core.compiler-driver-target-cfg-from-backend target)
        (& stdlib-roots.slots)
        (cli_svec.len (& stdlib-roots))
        (& cfgs.slots)
        (cli_svec.len (& cfgs))
        request.paths.debug-info
        opt-level
        true)))
  (let
    [_image-owner : i64
      (compiler_driver_core.compiler-driver-state-surface-arena state)]
    [status : i64
      (compile-cli-run-batch-entries-from
        state
        (& entries)
        0
        emit-ir
        has-target
        target
        stdlib-roots
        cfgs
        backend-mode
        opt-level
        0
        request)]
    (cfg
      embedded-stdlib-tlci
      (embedded_tlci.compiler-embedded-stdlib-tlci-forget-decoded! _image-owner)
      unit)
    status))

(define (compile-cli-run-windows-batch-entries-from
  [state : (& compiler_driver_core.CompilerDriverState)]
  [entries : (& entries cli_svec.Vec)]
  [index : i64]
  [stdlib-roots : cli_svec.Vec]
  [cfgs : (& cfgs cli_svec.Vec)]
  [backend-mode : be_state.CompilerBackendMode]
  [opt-level : i64]
  [previous-compat-arena : i64]
  [results : (&mut results cli_svec.Vec)]
  [request : (& CompileCliRequest)])
  (:cold) : i64
  (if (>= index (cli_svec.len entries))
    0
    (let
      ;; lint-allow: unused-variable
      [ordinal : i64 (/ index 4)]
      [_profile-start : unit
        (cfg
          compile-profile
          (compiler_driver_core.compiler-driver-batch-profile-start-entry!
            (compiler_driver_core.compiler-driver-state-profile state)
            ordinal)
          unit)]
      [input-path : String (cli_svec.get entries index "")]
      [object-path : String (cli_svec.get entries (+ index 1) "")]
      [assembly-path : String (cli_svec.get entries (+ index 2) "")]
      [force-assembly : bool
        (string.eq (cli_svec.get entries (+ index 3) "auto") "force-assembly")]
      [home : arena.Arena (arena.current)]
      [compat : arena.Arena (arena.make)]
      [scratch : arena.Arena (arena.make)]
      [entry-result : ResultCompileCliWindowsBatchEntry
        (begin
          (unsafe
            (arena.set! scratch))
          (compile-cli-run-windows-batch-file
            state
            (owned_view.compiler-owned-shared-view input-path)
            object-path
            assembly-path
            force-assembly
            (owned_view.compiler-owned-shared-view stdlib-roots)
            cfgs
            backend-mode
            opt-level
            request))]
      [_profile-emit : unit
        (cfg
          compile-profile
          (compiler_driver_core.compiler-driver-batch-profile-mark!
            (compiler_driver_core.compiler-driver-state-profile state)
            ordinal
            "emit-complete")
          unit)]
      ;; Retire the exact scratch handle, as the Linux batch loop does (#9171).
      [scratch-end : i64 (arena.raw-handle scratch)]
      ;; Read the arena-backed result while `scratch` is still mapped. The
      ;; selected paths come from the outer parsed plan and the kind/category
      ;; strings are stable literals, so pushing them after restoring `home`
      ;; leaves no scratch-owned payload in the result vector.
      ;; A program lowered against the prebuilt stdlib calls into the sysroot
      ;; libstdlib.a, so its row tells the linker to add that archive.
      [archive : String
        (if (be_state.compiler-backend-state-archive-runtime?
          (compiler_driver_core.compiler-driver-state-backend state))
          "stdlib-archive"
          "none")]
      [status : i64
        (begin
          (compiler_driver_core.compiler-driver-restore-arena-owner-current!
            (arena.raw-handle home))
          (match entry-result
            [(Ok kind path category)
              (cli_svec.push-ref!
                results
                (owned_view.compiler-owned-shared-view input-path))
              (cli_svec.push-ref! results kind)
              (cli_svec.push-ref! results path)
              (cli_svec.push-ref! results category)
              (cli_svec.push-ref! results archive)
              0]
            [(Err entry-status) entry-status]))]
      (begin
        (allocation_profile.compiler-allocation-profile-control!
          (compiler_driver_core.compiler-driver-state-allocation-profile state)
          2
          "batch-pre-release"
          "entry-scratch-saved"
          scratch-end)
        (allocation_profile.compiler-allocation-profile-control!
          (compiler_driver_core.compiler-driver-state-allocation-profile state)
          2
          "batch-pre-release"
          "compiler-entry"
          (allocation_profile.compiler-allocation-profile-entry-arena-handle
            (compiler_driver_core.compiler-driver-state-allocation-profile
              state)))
        (unsafe
          (arena.set! compat))
        (cfg
          compile-profile
          (compiler_driver_core.compiler-driver-state-release-file-state-profiled!
            state
            ordinal)
          (compiler_driver_core.compiler-driver-state-release-file-state! state))
        (allocation_profile.compiler-allocation-profile-control!
          (compiler_driver_core.compiler-driver-state-allocation-profile state)
          2
          "batch-post-release"
          "entry-scratch-saved"
          scratch-end)
        (compiler_driver_core.compiler-driver-restore-arena-owner-current!
          (arena.raw-handle home))
        (unsafe
          (arena.tl_arena_destroy scratch-end))
        (compiler_driver_core.compiler-driver-state-install-pools! state)
        (compiler_driver_core.compiler-driver-state-install-interns! state)
        (if (= previous-compat-arena 0)
          unit
          (unsafe
            (arena.tl_arena_destroy previous-compat-arena)))
        (compiler_driver_core.compiler-driver-allocation-profile-snapshot-for-job!
          (compiler_driver_core.compiler-driver-state-typecheck state)
          "batch-steady"
          (compiler_driver_core.compiler-driver-state-owned-lower-state state))
        (allocation_profile.compiler-allocation-profile-control!
          (compiler_driver_core.compiler-driver-state-allocation-profile state)
          2
          "batch-steady"
          "batch-compat-reset"
          (arena.raw-handle compat))
        (cfg
          compile-profile
          (compiler_driver_core.compiler-driver-batch-profile-mark!
            (compiler_driver_core.compiler-driver-state-profile state)
            ordinal
            "scratch-destroy-steady")
          unit)
        (if (= status 0)
          (compile-cli-run-windows-batch-entries-from
            state
            entries
            (+ index 4)
            stdlib-roots
            cfgs
            backend-mode
            opt-level
            (arena.raw-handle compat)
            results
            request)
          (begin
            (events.report-error
              (str_cat.str-cat
                "\ncompile: batch source failed: "
                input-path
                "\n"))
            status))))))

(define (compile-cli-windows-batch-result-plan
  [results : (& results cli_svec.Vec)])
  (:cold) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    [index : i64 0]
    [count : i64 (cli_svec.len results)]
    (while (< index count)
      (text_buf.append! out (cli_svec.get results index ""))
      (text_buf.append! out "|")
      (text_buf.append! out (cli_svec.get results (+ index 1) ""))
      (text_buf.append! out "|")
      (text_buf.append! out (cli_svec.get results (+ index 2) ""))
      (text_buf.append! out "|")
      (text_buf.append! out (cli_svec.get results (+ index 3) ""))
      (text_buf.append! out "|")
      (text_buf.append! out (cli_svec.get results (+ index 4) ""))
      (text_buf.append! out "\n")
      (+= index 5))
    (text_buf.render out)))

(define (compile-cli-write-windows-batch-result-plan
  [plan-path : String]
  [results : (& results cli_svec.Vec)])
  (:cold) : i64
  (let
    [contents : String (compile-cli-windows-batch-result-plan results)]
    (match (io.try-write-file
      (& plan-path)
      (byte_buf.str-as-bytes (& contents)))
      [(OkIoUnit)
        (compiler_driver_core.compiler-driver-report-compile-written
          (be_state.CompilerBackendTarget.Windows)
          "result-plan"
          (& plan-path))
        0]
      [(ErrIoUnit error)
        (cdiag.compiler-diagnostic-report-tool-error
          (ToolWrite)
          (& plan-path)
          (&
            (str_cat.str-cat
              "compile: cannot write Windows COFF result plan "
              (string.copy (& plan-path))
              ": "
              (io.error-message error)
              "\n")))
        1])))

(define (compile-cli-run-windows-batch-entries
  [state : (& compiler_driver_core.CompilerDriverState)]
  [entries : cli_svec.Vec]
  [result-plan-path : String]
  [stdlib-roots : cli_svec.Vec]
  [cfgs : cli_svec.Vec]
  [backend-mode : be_state.CompilerBackendMode]
  [opt-level : i64]
  [request : (& CompileCliRequest)])
  (:cold) : i64
  (let
    [results : cli_svec.Vec (cli_svec.new)]
    [_tables : unit
      (compile-cli-batch-persistent-table-storage-ensure!
        state
        (/ (cli_svec.len (& entries)) 4))]
    [_warm-tli : unit
      (when
        (not request.shared-object)
        (with-scratch
          (tli_cli.tli-batch-cache-warm-for-names!
            (& request.paths)
            (target_cfg.CompilerTargetCfg.Windows)
            (& stdlib-roots.slots)
            (cli_svec.len (& stdlib-roots))
            (& cfgs.slots)
            (cli_svec.len (& cfgs))
            request.paths.debug-info
            opt-level
            true)))]
    [_image-owner : i64
      (compiler_driver_core.compiler-driver-state-surface-arena state)]
    [status : i64
      (compile-cli-run-windows-batch-entries-from
        state
        (& entries)
        0
        stdlib-roots
        cfgs
        backend-mode
        opt-level
        0
        (&mut results)
        request)]
    (cfg
      embedded-stdlib-tlci
      (embedded_tlci.compiler-embedded-stdlib-tlci-forget-decoded! _image-owner)
      unit)
    (if (= status 0)
      (compile-cli-write-windows-batch-result-plan result-plan-path (& results))
      status)))

(define (compile-cli-run-batch-from
  [state : (& compiler_driver_core.CompilerDriverState)]
  [text : String]
  [manifest : (& str)]
  [start : i64]
  [line : i64]
  [emit-ir : bool]
  [has-target : bool]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [cfgs : cli_svec.Vec]
  [backend-mode : be_state.CompilerBackendMode]
  [opt-level : i64]
  [request : (& CompileCliRequest)])
  (:cold) : i64
  (match (compile-cli-batch-parse-entries-from
    (& text)
    start
    line
    (string.string-length text))
    [(Ok entries)
      (let
        [validation-status : i64
          (compile-cli-batch-validate-entries
            (& entries)
            manifest
            (& request.paths.cwd)
            emit-ir
            target)]
        (when (not (= validation-status 0)) (return validation-status)))
      (let
        [_install-preflight-state : unit
          (begin
            ;; The all-source inline preflight must fail before any batch
            ;; output is written. Route its compatibility load/typecheck work
            ;; through this batch's already-owned pools and intern table so the
            ;; first entry reset can destroy that residency. Leaving the
            ;; process-default owners installed retains the largest later
            ;; preflight source beside every subsequent compile.
            (compiler_driver_core.compiler-driver-state-install-pools! state)
            (compiler_driver_core.compiler-driver-state-install-interns! state))]
        [inline-test-status : i64
          (compile-cli-run-batch-inline-tests
            entries
            target
            (owned_view.compiler-owned-shared-view stdlib-roots)
            cfgs)]
        (if (= inline-test-status 0)
          (compile-cli-run-batch-entries
            state
            entries
            emit-ir
            has-target
            target
            stdlib-roots
            cfgs
            backend-mode
            opt-level
            request)
          inline-test-status))]
    [(Err status) status]))

(define (compile-cli-run-windows-batch-from
  [state : (& compiler_driver_core.CompilerDriverState)]
  [text : String]
  [start : i64]
  [line : i64]
  [result-plan-path : String]
  [target : be_state.CompilerBackendTarget]
  [stdlib-roots : cli_svec.Vec]
  [cfgs : cli_svec.Vec]
  [backend-mode : be_state.CompilerBackendMode]
  [opt-level : i64]
  [request : (& CompileCliRequest)])
  (:cold) : i64
  (match (compile-cli-windows-batch-parse-entries-from
    text
    start
    line
    (string.string-length text))
    [(Ok entries)
      (let
        [_install-preflight-state : unit
          (begin
            (compiler_driver_core.compiler-driver-state-install-pools! state)
            (compiler_driver_core.compiler-driver-state-install-interns! state))]
        [inline-test-status : i64
          (compile-cli-run-windows-batch-inline-tests
            entries
            target
            (owned_view.compiler-owned-shared-view stdlib-roots)
            cfgs)]
        (if (= inline-test-status 0)
          (compile-cli-run-windows-batch-entries
            state
            entries
            result-plan-path
            stdlib-roots
            cfgs
            backend-mode
            opt-level
            request)
          inline-test-status))]
    [(Err status) status]))

(define (compile-cli-remove-stale-windows-batch-plan [plan-path : String])
  (:cold) : i64
  (match (fs.try-remove-file-if-exists (& plan-path))
    [(OkIoUnit) 0]
    [(ErrIoUnit error)
      (events.report-error
        (str_cat.str-cat
          "compile: cannot remove stale Windows COFF result plan "
          plan-path
          ": "
          (io.error-message error)
          "\n"))
      1]))

(define (compile-cli-run-batch
  [config : CompileCliBatchConfig]
  [request : (& CompileCliRequest)])
  (:cold) : i64
  (let
    [state : compiler_driver_core.CompilerDriverState
      (compiler_driver_core.compiler-driver-state-session-program-cache-disable
        (compiler_driver_core.compiler-driver-state-new-for-compile-with-load-session
          (load.compiler-load-session-state-new-with-paths
            false
            (& request.paths))
          (allocation_profile.CompilerAllocationProfile
            request.allocation-profile-session.word)))]
    (match config
      [(Config
          batch-path
          emit-ir
          has-target
          target
          stdlib-roots
          cfgs
          backend-mode
          opt-level
          has-windows-coff-plan
          windows-coff-plan-path)
        (let
          [telemetry-path : String
            (if (events.compiler-telemetry?)
              (string.copy (& batch-path))
              "")]
          [status : i64
            (begin
              (compiler_driver_core.compiler-driver-state-prefix-cache-enable!
                state)
              (compiler_driver_core.compiler-driver-state-prefix-cache-clear!
                state)
              (compiler_driver_core.compiler-driver-state-retain-stdlib-proofs!
                state)
              (tli_cli.tli-batch-cache-begin!)
              (be_state.compiler-backend-state-set-shared-object-code-model!
                (compiler_driver_core.compiler-driver-state-backend (& state))
                request.shared-object)
              (let
                [remove-status : i64
                  (if has-windows-coff-plan
                    (compile-cli-remove-stale-windows-batch-plan
                      (string.copy (& windows-coff-plan-path)))
                    0)]
                (if (not (= remove-status 0))
                  remove-status
                  (match (if (events.machine?)
                    (io.try-read-file (& batch-path))
                    (io.OkIoBytes (io.read-file (string.copy (& batch-path)))))
                    [(ErrIoBytes _)
                      (events.report-error "tl: read-file failed\n")
                      134]
                    [(OkIoBytes contents)
                      (if has-windows-coff-plan
                        (compile-cli-run-windows-batch-from
                          (& state)
                          (byte_buf.to-string contents)
                          0
                          1
                          windows-coff-plan-path
                          target
                          stdlib-roots
                          cfgs
                          backend-mode
                          opt-level
                          request)
                        (compile-cli-run-batch-from
                          (& state)
                          (byte_buf.to-string contents)
                          (& batch-path)
                          0
                          1
                          emit-ir
                          has-target
                          target
                          stdlib-roots
                          cfgs
                          backend-mode
                          opt-level
                          request))]))))]
          (if request.prefix-cache-stats
            (compiler_driver_core.compiler-driver-state-prefix-cache-print-stats
              state
              "compile-batch")
            unit)
          (when
            (events.compiler-telemetry?)
            (with-scratch
              (let
                [cache (& state.typecheck-prefix-cache)]
                [out : events.EventRecord
                  (events.begin-record "compiler-cache")]
                (events.string-field (&mut out) "cache" "typecheck-prefix")
                (events.string-field (&mut out) "path" (& telemetry-path))
                (events.int-field
                  (&mut out)
                  "hits"
                  (tc_core.tc-prefix-snapshot-cache-hit-count-for-state cache))
                (events.int-field
                  (&mut out)
                  "misses"
                  (tc_core.tc-prefix-snapshot-cache-miss-count-for-state cache))
                (events.int-field
                  (&mut out)
                  "stores"
                  (tc_core.tc-prefix-snapshot-cache-store-count-for-state cache))
                (events.finish-record! out))))
          (tli_cli.tli-batch-cache-end!)
          (compiler_driver_core.compiler-driver-state-release-stdlib-proofs!
            state)
          (compiler_driver_core.compiler-driver-state-prefix-cache-clear! state)
          (compiler_driver_core.compiler-driver-state-prefix-cache-disable!
            state)
          status)])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (compile-cli-emit-tli-svec-find
    [items : (& cli_svec.Vec)]
    [target : (& str)])
    (:cold) : i64
    (for [i (iterator.range 0 (cli_svec.len items))]
      (when (string.eq (& (array-ref items.slots i)) target) (return i)))
    -1))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (compile-cli-emit-tli-file-sha256 [path : (& str)])
    (:cold) : (Array u8 32)
    (match (io.try-read-file path)
      [(OkIoBytes raw)
        (tli_extract.tli-extract-sha256 (byte_buf.as-bytes (& raw)))]
      [(ErrIoBytes _) (make-array u8 32)])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (compile-cli-emit-tli-pre-sources
    [load-state : (& load.CompilerLoadSessionState)]
    [decls : (& ast.AstDeclList)]
    [paths : (& ast.AstDeclPathList)]
    [modules : (& ast.AstDeclModuleList)]
    [input-path : (& str)])
    (:cold) : (__tl_dyn-array tli_extract.TliSource)
    (let
      [count : i64 (ast.ast-decl-list-len decls)]
      [seen-paths : cli_svec.Vec (cli_svec.new)]
      [seen-mods : cli_svec.Vec (cli_svec.new)]
      [last-path : String ""]
      [last-slot : i64 -1]
      [root-mod-id : i64 (csym.compiler-symbol-root-module-id)]
      (for [index (iterator.range 0 count)]
        (let
          [path : String (ast.ast-decl-path-list-get paths index "")]
          [mod-id : i64
            (ast.ast-decl-module-list-get-id modules index root-mod-id)]
          [mod-name : String
            (if (csym.compiler-symbol-root-module-id? mod-id)
              ""
              (ci.intern-str mod-id))]
          (unless
            (or
              (= (string.string-length (& path)) 0)
              (source_text.starts-with? (& path) "<tli-stdlib>:")
              (load.compiler-load-stdlib-import? (& path))
              (source_text.starts-with? (& mod-name) "stdlib.")
              (and
                (> (string.string-length (& mod-name)) 0)
                (load.compiler-load-session-state-tli-has-module?
                  load-state
                  (& mod-name))))
            (let
              [slot : i64
                (if (and (>= last-slot 0) (string.eq (& last-path) (& path)))
                  last-slot
                  (compile-cli-emit-tli-svec-find (& seen-paths) (& path)))]
              (if (< slot 0)
                (let
                  [fresh : i64 (cli_svec.len (& seen-paths))]
                  (cli_svec.push-ref! (&mut seen-paths) (string.copy (& path)))
                  (cli_svec.push-ref!
                    (&mut seen-mods)
                    (string.copy (& mod-name)))
                  (set! last-path path)
                  (set! last-slot fresh))
                (begin
                  (set! last-path path)
                  (set! last-slot slot)
                  (when
                    (and
                      (=
                        (string.string-length
                          (& (array-ref seen-mods.slots slot)))
                        0)
                      (> (string.string-length (& mod-name)) 0))
                    (set! (array-ref seen-mods.slots slot) mod-name))))))))
      (when
        (= (cli_svec.len (& seen-paths)) 0)
        (cli_svec.push-ref! (&mut seen-paths) (string.copy input-path))
        (cli_svec.push-ref! (&mut seen-mods) ""))
      (let
        [n : i64 (cli_svec.len (& seen-paths))]
        [out : (__tl_dyn-array tli_extract.TliSource)
          (__tl_make-array tli_extract.TliSource n)]
        (for [i (iterator.range 0 n)]
          (let
            [path : String (string.copy (& (array-ref seen-paths.slots i)))]
            [raw-mod : String (string.copy (& (array-ref seen-mods.slots i)))]
            [mod-name : String
              (if (> (string.string-length (& raw-mod)) 0)
                raw-mod
                (load.compiler-load-canonical-module-id-from-path (& path)))]
            [digest : (Array u8 32) (compile-cli-emit-tli-file-sha256 (& path))]
            (set!
              (array-ref out i)
              (tli_extract.TliSource mod-name path digest))))
        out))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (compile-cli-emit-tli-filter-generated-sources
    [load-state : (& load.CompilerLoadSessionState)]
    [pre-count : i64]
    [raw-all : (& (__tl_dyn-array tli_extract.TliSource))])
    (:cold) : (__tl_dyn-array tli_extract.TliSource)
    (let
      [total : i64 (array-length (deref raw-all))]
      [keep : (__tl_dyn-array bool) (__tl_make-array bool total)]
      [kept : i64 0]
      (for [i (iterator.range 0 total)]
        (let
          [ok : bool
            (or
              (< i pre-count)
              (not
                (load.compiler-load-session-state-tli-has-module?
                  load-state
                  (& (array-ref (deref raw-all) i).module-name))))]
          (set! (array-ref keep i) ok)
          (when ok (+= kept 1))))
      (let
        [out : (__tl_dyn-array tli_extract.TliSource)
          (__tl_make-array tli_extract.TliSource kept)]
        [dst : i64 0]
        (for [i (iterator.range 0 total)]
          (when
            (array-ref keep i)
            (set!
              (array-ref out dst)
              (tli_extract.TliSource
                (string.copy (& (array-ref (deref raw-all) i).module-name))
                (string.copy (& (array-ref (deref raw-all) i).path))
                (array-ref (deref raw-all) i).digest))
            (+= dst 1)))
        out))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (compile-cli-emit-tli-snapshot-external-imports!
    [bundle : (&mut tli_types.TliBundle)]
    [load-state : (& load.CompilerLoadSessionState)])
    (:cold) : unit
    (for [m (iterator.range 0 (array-length bundle.modules))]
      (for [i
        (iterator.range 0 (array-length (array-ref bundle.modules m).imports))]
        (let
          [imp-name : String
            (string.copy
              (& (array-ref (array-ref bundle.modules m).imports i).module-name))]
          (match (load.compiler-load-session-state-tli-module-sha256
            load-state
            (& imp-name))
            [(Some ext-digest)
              (set!
                (array-ref (array-ref bundle.modules m).imports i).interface-sha256
                ext-digest)]
            [(None) unit]))))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (compile-cli-run-emit-tli [config : CompileCliEmitTliConfig])
    (:cold) : i64
    (match config
      [(CompileCliEmitTliConfig input-path output-path target stdlib-roots cfgs)
        (compiler_driver_core.compiler-driver-reset-file-state!)
        (let
          [emit-cfgs : sym_i64_env.SymI64Env
            (compiler_driver_core.compiler-driver-target-cfgs
              target
              (target_cfg.compiler-target-user-cfgs (& cfgs)))]
          [target-cfg : target_cfg.CompilerTargetCfg
            (compiler_driver_core.compiler-driver-target-cfg-from-backend
              target)]
          [load-state : load.CompilerLoadSessionState
            (load.compiler-load-serial-test-session-state)]
          (match (compiler_driver_core.compiler-driver-open-tli-catalog-for-session!
            (& load-state)
            (& input-path)
            target-cfg
            (& stdlib-roots)
            emit-cfgs
            0
            false)
            [(Err tli-msg)
              (compiler_driver_core.compiler-driver-finish-tli-hydrated-serial-session!)
              (events.report-error tli-msg)
              1]
            [(Ok)
              (match (events.compiler-phase
                "load"
                (& input-path)
                (compiler_driver_core.compiler-driver-load-file-with-runtime
                  (string.copy (& input-path))
                  (cli_svec.clone-vec (& stdlib-roots))
                  emit-cfgs))
                [(Err diag)
                  (compiler_driver_core.compiler-driver-emit-diagnostic!
                    (& (__tl-box-place diag)))
                  (compiler_driver_core.compiler-driver-finish-tli-hydrated-serial-session!)
                  (unless
                    (events.machine?)
                    (let
                      [source-read? : bool
                        (match (cdiag.compiler-diagnostic-code
                          (& (__tl-box-place diag)))
                          [(CompilerDiagnosticSomeString code)
                            (string.eq
                              code
                              (cdiag.compiler-diagnostic-code-load-source-read))]
                          [_ false])]
                      (io.print-error
                        (if source-read?
                          (compiler_driver_core.compiler-driver-render-source-diagnostic
                            (deref diag))
                          (cdiag.compiler-diagnostic-render
                            (& (__tl-box-place diag)))))))
                  1]
                [(Ok decls paths modules _)
                  (let
                    [pre-sources : (__tl_dyn-array tli_extract.TliSource)
                      (compile-cli-emit-tli-pre-sources
                        (& load-state)
                        (& decls)
                        (& paths)
                        (& modules)
                        (& input-path))]
                    [request : tc_api.TypecheckRequest
                      (tc_api.typecheck-request-serial
                        (ast.AstProgram.Program (box decls))
                        (ast.ast-decl-path-list-with-modules paths (& modules))
                        (cli_svec.clone-vec (& stdlib-roots))
                        (& (load.compiler-load-dirname (& input-path)))
                        emit-cfgs
                        (tc_core.tc-prefix-default-cache-scope))]
                    [cfg-digest : (Array u8 32)
                      (tli_extract.tli-extract-cfg-digest request.cfgs)]
                    [records : (__tl_dyn-array tli_extract.TliExtractModule)
                      (tli_extract.tli-extract-open-modules
                        (& request)
                        (& pre-sources))]
                    [job : tc_core.TcJobState request.job-state]
                    [producer : String
                      (build_identity.compiler-build-producer-identity)]
                    [target-triple : String
                      (tli_cli.tli-sysroot-target-triple target-cfg)]
                    (set! request.retain-global-call-effects true)
                    (match (events.compiler-phase
                      "typecheck"
                      (& input-path)
                      (tc_api.typecheck-compiler-request-checked request))
                      [(or (Partial diagnostics _ _ _) (Err diagnostics))
                        (compiler_driver_core.compiler-driver-emit-diagnostics!
                          (& (__tl-box-place diagnostics)))
                        (tc_core.tc-global-call-effects-finish! job)
                        (compiler_driver_core.compiler-driver-finish-tli-hydrated-serial-session!)
                        (unless
                          (events.machine?)
                          (io.print-error
                            (compiler_driver_core.compiler-driver-render-source-diagnostic
                              (cdiag.compiler-diagnostic-list-first
                                (& (__tl-box-place diagnostics))))))
                        1]
                      [(Ok _ ctx env checked-paths)
                        (let
                          [raw-all : (__tl_dyn-array tli_extract.TliSource)
                            (tli_extract.tli-extract-add-generated-sources
                              ctx
                              (& checked-paths)
                              (& pre-sources))]
                          [all-sources : (__tl_dyn-array tli_extract.TliSource)
                            (compile-cli-emit-tli-filter-generated-sources
                              (& load-state)
                              (array-length pre-sources)
                              (& raw-all))]
                          [all-records : (__tl_dyn-array
                            tli_extract.TliExtractModule)
                            (tli_extract.tli-extract-extend-records
                              records
                              (& all-sources))]
                          [bundle : tli_types.TliBundle
                            (tli_extract.tli-extract-checked
                              ctx
                              env
                              (& checked-paths)
                              (& all-sources)
                              all-records
                              (& cfg-digest)
                              0
                              producer
                              target-triple)]
                          (compile-cli-emit-tli-snapshot-external-imports!
                            (&mut bundle)
                            (& load-state))
                          (tc_core.tc-global-call-effects-finish! job)
                          (compiler_driver_core.compiler-driver-finish-tli-hydrated-serial-session!)
                          (if (not
                            (tli_extract.tli-extract-pin-imports! (&mut bundle)))
                            (begin
                              (events.report-error
                                "compile: TLI import cycle cannot pin module record digests\n")
                              1)
                            (let
                              [encoded : (__tl_dyn-array u8)
                                (tli_codec.tli-encode-bundle (& bundle))]
                              [buf : byte_buf.ByteBuf
                                (byte_buf.from-array encoded)]
                              (if (compiler_driver_core.compiler-driver-report-publish
                                (& output-path)
                                (compiler_driver_core.compiler-driver-publish-bytes
                                  (& output-path)
                                  (byte_buf.as-bytes (& buf))))
                                (begin
                                  (compiler_driver_core.compiler-driver-report-compile-written
                                    target
                                    "tli"
                                    (& output-path))
                                  0)
                                1))))]))])]))])))

(cfg
  (not
    (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci))
  (define (compile-cli-run-emit-tli [_config : CompileCliEmitTliConfig])
    (:cold) : i64
    (events.report-error
      "compile: --emit-tli requires checked frontend surface support\n")
    1))

(define (compile-cli-run-action
  [action : CompileCliAction]
  [request : (& CompileCliRequest)])
  (:cold) : i64
  (match action
    [(Run config)
      (begin
        (cfg
          compile-startup-profile
          (startup_profile.compiler-startup-profile-mark-cli-compile-action!)
          unit)
        (match config
          [(Config
              input-path
              output-path
              emit-ir
              pic
              has-target
              target
              stdlib-roots
              cfgs
              backend-mode
              opt-level)
            (let
              [_state-begin : unit
                (cfg
                  compile-startup-profile
                  (startup_profile.compiler-startup-profile-mark-driver-state-begin!)
                  unit)]
              [state : compiler_driver_core.CompilerDriverState
                (compiler_driver_core.compiler-driver-state-new-for-compile-with-load-session
                  (load.compiler-load-session-state-new-with-paths
                    false
                    (& request.paths))
                  (allocation_profile.CompilerAllocationProfile
                    request.allocation-profile-session.word))]
              [_state-end : unit
                (cfg
                  compile-startup-profile
                  (startup_profile.compiler-startup-profile-mark-driver-state-end!)
                  unit)]
              [status : i64
                (compile-cli-run-compile-file
                  (& state)
                  input-path
                  output-path
                  emit-ir
                  pic
                  has-target
                  target
                  stdlib-roots
                  cfgs
                  backend-mode
                  opt-level
                  true
                  request)]
              (begin
                (cfg
                  compile-startup-profile
                  (startup_profile.compiler-startup-profile-print!)
                  unit)
                status))]))]
    [(EmitTli config) (compile-cli-run-emit-tli config)]
    [(Batch config) (compile-cli-run-batch config request)]
    [(Error message)
      (events.report-error message)
      1]))

(define (compile-cli-run [count : i64])
  (:cold) : i64
  (let
    [request : CompileCliRequest (compile-cli-request)]
    [args : cli_option.CliArgs (cli_option.cli-args "compile" "" 2 count)]
    [action : CompileCliAction (compile-cli-dispatch args (&mut request))]
    [profile? : bool request.allocation-profile]
    (if profile?
      (begin
        (set!
          request.allocation-profile-session
          (allocation_profile.compiler-allocation-profile-start))
        (compiler_driver_core.compiler-driver-allocation-profile-snapshot!
          request.allocation-profile-session
          "start"))
      unit)
    (let
      [status : i64
        (load.compiler-command-session-finish
          (load.compiler-command-session-enter (& request.paths))
          (compile-cli-run-action action (& request)))]
      (if profile?
        (begin
          ;; Diagnostics do not all include a trailing newline. Keep the
          ;; final machine-readable phase on its own line after failures.
          (if (= status 0)
            unit
            (if (events.machine?)
              (events.write-progress "\n")
              (io.print-error "\n")))
          (compiler_driver_core.compiler-driver-allocation-profile-snapshot!
            request.allocation-profile-session
            "complete")
          unit)
        unit)
      status)))