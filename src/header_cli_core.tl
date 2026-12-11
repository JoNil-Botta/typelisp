;; header_cli_core.tl - Self-hosted `header` command: render the C header of a
;; source file's C exports (#7397).
;;
;; Main-free, like `expand_cli_core.tl`. The command loads and typechecks the
;; file, builds the validated `compiler_ffi_abi` table for the exports named
;; with `--export`, and prints `ffi_header_core`'s rendering (or, with
;; `--emit-abi`, the table's canonical serialization) to stdout or `--out`.
;; An export with a raw-pointer result is admitted only when an unoptimized
;; lowering of the same source proves the pointer post-return safe (#7690).
;; It never assembles, archives, links, runs a preprocessor or needs a C
;; compiler.
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.io)
(import stdlib.string)
(import stdlib.byte_buf)
(import stdlib.vector)
(import (vector.vector String) as header_svec)
(import sym_i64_env)
(import cli_option_core as cli_option)
(import compiler_target_cfg_core as target_cfg)
(import compiler_driver_core)
(import compiler_load as cload)
(import compiler_ast_types as ast)
(import compiler_intern as ci)
(import compiler_diagnostic as cdiag)
(import compiler_parse_core as parse_core)
(import compiler_check_core as check_core)
(import compiler_typecheck_api as tc_api)
(import compiler_typecheck_core as tc)
(import compiler_abi)
(import compiler_ffi_abi as abi)
(import compiler_ffi_abi_return_provenance as provenance)
(import compiler_lower as lower)
(import compiler_pointer_proof_input as proof)
(import ffi_header_core as header)

(defstruct HeaderConfig
  (input-path String)
  (exports header_svec.Vec)
  (out-path String)
  (emit-abi bool)
  (options cload.ResolvedCompilerConfig)
  (paths cli_option.CompilerInvocationPaths))

(defenum ResultHeaderConfig
  (:must-use)
  (Ok HeaderConfig)
  (Err String))

(define (header-target-abi [target : (& target_cfg.CompilerTargetCfg)]) : compiler_abi.CompilerRegTargetAbi
  (match target
    [(Linux) compiler_abi.CompilerRegTargetAbi.Linux]
    [(Windows) compiler_abi.CompilerRegTargetAbi.Windows]))

;; The entry module's name: its `(module NAME)` declaration, else the file
;; name without directory and `.tl`.
(define (header-module-name
  [decls : (& ast.AstDeclList)]
  [paths : (& ast.AstDeclPathList)]
  [path : (& str)]) : String
  (let
    [n : i64 (ast.ast-decl-list-len decls)]
    [i : i64 0]
    (while (< i n)
      (when
        (string.eq (& (ast.ast-decl-path-list-get paths i "")) path)
        (match (ast.ast-decl-list-ref-borrowed decls i)
          [(Module name) (return (ci.intern-syntax-name-text-or name ""))]
          [_ unit]))
      (+= i 1))
    (let
      [len : i64 (string.string-length path)]
      [start : i64 len]
      (while (and
        (> start 0)
        (!= (string.char-at path (- start 1)) '/')
        (!= (string.char-at path (- start 1)) '\\'))
        (set! start (- start 1)))
      (let
        [stem-len : i64
          (if (and
            (>= (- len start) 3)
            (string.eq (& (string.substring path (- len 3) 3)) ".tl"))
            (- (- len start) 3)
            (- len start))]
        (string.substring path start stem-len)))))

;; Admit TABLE only when every raw-pointer result is post-return safe, proven
;; from the evidence of an unoptimized lowering of SOURCE (#7690).
(define (header-check-return-provenance
  [path : String]
  [source : String]
  [stdlib-roots : header_svec.Vec]
  [cfg-names : header_svec.Vec]
  [target : compiler_abi.CompilerRegTargetAbi]
  [table : abi.FfiAbiTable])
  (:cold) : abi.ResultFfiAbiTable
  (if (not (provenance.ffi-abi-table-has-pointer-result? (& table)))
    (Ok table)
    (let
      [input : proof.PointerProofInput (proof.pointer-proof-input-new)]
      [request : lower.CompilerLowerRequest
        (lower.compiler-lower-request
          (match target
            [(Linux) lower.CompilerLowerMode.LinuxScalar]
            [(Windows) lower.CompilerLowerMode.WindowsScalar]))]
      (set! request.pointer-proof (Requested input))
      (set! request.stdlib-roots stdlib-roots)
      (set! request.cfg-names cfg-names)
      (let
        [lowered : lower.ResultCompilerLower
          (lower.lower-compiler-source-with-request path source (& request))]
        ;; The lowering's arenas, released on every path once the verdicts
        ;; and diagnostics no longer need them.
        [owner-address : i64
          (match (& lowered)
            [(Ok _ _ owner) owner.address]
            [(Err _) 0])]
        [diagnostics : cdiag.CompilerDiagnosticList
          (match (lower.lower-compiler-pointer-proof-result (& request) lowered)
            [(Err error)
              (let
                ;; The cause may name strings of the evidence arena, which is
                ;; released below.
                [cause : cdiag.CompilerDiagnostic
                  (cdiag.compiler-diagnostic-copy (deref error))]
                [found : cdiag.CompilerDiagnosticList
                  (provenance.ffi-abi-table-unproven-return-provenance
                    (& table)
                    (cdiag.compiler-diagnostic-message (& cause)))]
                (cdiag.compiler-diagnostic-list-push! (&mut found) cause)
                found)]
            [(Ok program _ _ _)
              (provenance.ffi-abi-table-check-return-provenance
                (& table)
                (& program)
                input)])]
        (when
          (!= owner-address 0)
          (compiler_driver_core.compiler-driver-release-lower-arenas-after-emit!
            (lower.compiler-lower-state-from-address owner-address)))
        (proof.pointer-proof-input-release! input)
        (if (> (cdiag.compiler-diagnostic-list-count diagnostics) 0)
          (Err diagnostics)
          (Ok table))))))

;; Load and typecheck SOURCE as the entry file PATH, then build the validated
;; C export table for REQUESTED. The flow is `compiler-expand-source-at`'s.
;; CFG-NAMES are the user cfgs within CFGS.
(define (header-table-from-source
  [path : String]
  [source : String]
  [stdlib-roots : header_svec.Vec]
  [cfg-names : header_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [target : compiler_abi.CompilerRegTargetAbi]
  [requested : (& header_svec.Vec)])
  (:cold) : abi.ResultFfiAbiTable
  (check_core.compiler-check-reset-pools!)
  (tc.compiler-typecheck-reset-file-state!)
  (match (cload.compiler-load-core-macro-prelude-with-roots-cfg
    (sym_i64_env.sym-i64-empty)
    (& stdlib-roots)
    cfgs)
    [(Err diag) (Err (cdiag.compiler-diagnostic-list-single (deref diag)))]
    [(Ok prelude-decls prelude-paths prelude-modules prelude-seen)
      (match (parse_core.parse-ast-source-recovery-diagnostic-with-cfg
        (string.copy (& path))
        (& source)
        cfgs)
        [(Fatal diagnostics) (Err (deref diagnostics))]
        [(Parsed program diagnostics)
          (if (> (cdiag.compiler-diagnostic-list-count (deref diagnostics)) 0)
            (Err (deref diagnostics))
            (match (cload.compiler-load-program-with-paths-and-roots-expect-cfg
              (& path)
              program
              prelude-seen
              (& stdlib-roots)
              No
              cfgs
              (cload.compiler-load-parse-identity
                (& path)
                (& (cload.compiler-load-canonical-module-id-from-path (& path)))
                No))
              [(Err diag)
                (Err (cdiag.compiler-diagnostic-list-single (deref diag)))]
              [(Ok entry-decls entry-paths entry-modules _)
                (let
                  [decls : ast.AstDeclList
                    (cload.compiler-load-decl-list-append
                      (& prelude-decls)
                      entry-decls)]
                  [paths : ast.AstDeclPathList
                    (cload.compiler-load-decl-path-list-append
                      (&
                        (ast.ast-decl-path-list-with-modules
                          prelude-paths
                          prelude-modules))
                      (&
                        (ast.ast-decl-path-list-with-modules
                          entry-paths
                          entry-modules)))]
                  [module : String
                    (header-module-name (& decls) (& paths) (& path))]
                  (match (tc_api.typecheck-compiler-program-with-paths-checked-cache
                    (ast.ast-program decls)
                    (ast.clone-ast-decl-path-list paths)
                    (header_svec.clone-vec (& stdlib-roots))
                    (& (cload.compiler-load-dirname (& path)))
                    cfgs
                    "typecheck-prefix-header")
                    [(Ok _ ctx _ _)
                      (match (abi.ffi-abi-table-from-checked
                        ctx
                        (& paths)
                        (& path)
                        (& source)
                        module
                        target
                        requested)
                        [(Ok table)
                          (header-check-return-provenance
                            path
                            source
                            stdlib-roots
                            cfg-names
                            target
                            table)]
                        [(Err diagnostics) (Err diagnostics)])]
                    [(Partial diagnostics _ _ _) (Err (deref diagnostics))]
                    [(Err diagnostics) (Err (deref diagnostics))]))]))])]))

(define (header-config-from [start : i64] [count : i64])
  (:cold) : ResultHeaderConfig
  (let
    [args : cli_option.CliArgs
      (cli_option.cli-args
        "header"
        "--export <name> --out <file> --emit-abi --stdlib-root <dir> --cfg <name> --target <target> --backend-mode <mode> --opt-level <0|1|2|s> -Os --debug|-g|--backtrace"
        start
        count)]
    [input-path : String ""]
    [has-input : bool false]
    [exports : header_svec.Vec (header_svec.new)]
    [out-path : String ""]
    [has-out : bool false]
    [emit-abi : bool false]
    [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(cli_option.cli-compile-option! (&mut options) (&mut args)) unit]
        [(string.eq args.name "--export")
          (header_svec.push-ref!
            (&mut exports)
            (cli_option.cli-args-value (& args)))]
        [(string.eq args.name "--out")
          (if has-out
            (cli_option.cli-args-fail!
              (&mut args)
              "header: --out was provided more than once")
            (begin
              (set! out-path (cli_option.cli-args-value (& args)))
              (set! has-out true)))]
        [(string.eq args.name "--emit-abi") (set! emit-abi true)]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg! (&mut args) "header: unknown flag ")]
        [has-input
          (cli_option.cli-args-fail-arg!
            (&mut args)
            "header: unexpected argument ")]
        [else
          (set! input-path (string.copy (& args.arg)))
          (set! has-input true)]))
    (cli_option.cli-option-validate-target-cfg! (&mut args) (& options) true)
    (cond
      [args.failed (Err args.error)]
      [(not has-input) (Err "header: expected a source file")]
      [(= exports.len 0)
        (Err "header: name at least one C export with --export <name>")]
      [else
        (Ok
          (HeaderConfig
            input-path
            exports
            out-path
            emit-abi
            (cload.compiler-resolve-source-config (& options))
            options.paths))])))

(define (header-report-diagnostics [diagnostics : cdiag.CompilerDiagnosticList])
  (:cold) : unit
  (let
    [count : i64 (cdiag.compiler-diagnostic-list-count diagnostics)]
    [index : i64 0]
    [sources : cdiag.CompilerDiagnosticSources
      (compiler_driver_core.compiler-driver-diagnostic-sources-new)]
    (while (< index count)
      (io.print-error
        (compiler_driver_core.compiler-driver-render-source-diagnostic-from
          (&mut sources)
          (cdiag.compiler-diagnostic-list-get diagnostics index)))
      (set! index (+ index 1)))))

;; The text the command prints for TABLE.
(define (header-output [table : (& abi.FfiAbiTable)] [emit-abi : bool]) : String
  (if emit-abi
    (abi.ffi-abi-table-serialize table)
    (header.ffi-header-render table)))

(define (header-run [config : HeaderConfig])
  (:cold) : i64
  (match (io.try-read-file (& config.input-path))
    [(ErrIoBytes error)
      (io.print-error
        (str_cat.str-cat
          "header: cannot read '"
          config.input-path
          "': "
          (io.error-message error)
          "\n"))
      1]
    [(OkIoBytes contents)
      (match (header-table-from-source
        (string.copy (& config.input-path))
        (byte_buf.to-string contents)
        (header_svec.clone-vec (& config.options.stdlib-bindings))
        (header_svec.clone-vec (& config.options.values.cfgs))
        (target_cfg.compiler-target-cfgs-with-names
          config.options.values.target
          (header_svec.clone-vec (& config.options.values.cfgs)))
        (header-target-abi (& config.options.values.target))
        (& config.exports))
        [(Err diagnostics)
          (header-report-diagnostics diagnostics)
          1]
        [(Ok table)
          (let
            [text : String (header-output (& table) config.emit-abi)]
            (if (string.eq (& config.out-path) "")
              (begin
                (io.print-format "{}" text)
                0)
              (let
                [status : i64
                  (io.write-file-status
                    (& config.out-path)
                    (byte_buf.str-as-bytes (& text)))]
                (if (= status 0)
                  0
                  (begin
                    (io.print-error
                      (str_cat.str-cat
                        "header: "
                        (io.write-file-failure-message
                          (& config.out-path)
                          status)
                        "\n"))
                    1)))))])]))

(define (header-run-from [start : i64] [count : i64])
  (:cold) : i64
  (match (header-config-from start count)
    [(Ok config)
      (cload.compiler-command-session-finish
        (cload.compiler-command-session-enter (& config.paths))
        (header-run config))]
    [(Err message)
      (io.print-error (str_cat.str-cat message "\n"))
      1]))