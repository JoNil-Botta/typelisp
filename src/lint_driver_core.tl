(import stdlib.byte_buf)
(import cli_event_core as events)
(import compiler_driver_core)
(import build_run_core)

;; lint_driver_core.tl - Driver logic for the selfhost `typelisp lint` tool:
;; load a TypeLisp source, run the lint_core rules over its program, and
;; render each finding through the shared source diagnostic renderer. Kept
;; main-less so both the CLI dispatcher (`main.tl`) and the runnable smoke
;; (`lint_driver_smoke.tl`) can import it. Warn-only by default; callers can pass
;; `--check` after the input path to exit non-zero when findings remain, or
;; `--format flat` for the stable `path:line:col: message` machine format. The
;; deprecated string.concat rule and staged migration rules are opt-in.
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.arena)
(import stdlib.vector)
(import (vector.vector String) as lint_svec)
(import compiler_check_core)
(import compiler_semantic_lint_facts as semantic)
(import compiler_ast_types as ast)
(import compiler_builtin_ids as cbi)
(import compiler_cfg_core as cfg_core)
(import compiler_target_cfg_core as target_cfg)
(import compiler_load)
(import compiler_diagnostic as cdiag)
(import compiler_typecheck_core as tc)
(import compiler_intern as ci)
(import compiler_parse_core as parser)
(import read as reader)
(import token)
(import (vector.vector ast.AstSourceSpan core) as lint_spans)
(import cli_option_core as cli_option)
(import lint_core)
(import compiler_ctfe as ctfe)
(import lint_manual_result)
(import lint_match_coverage)
(import lint_config_core as lint_config)
(import config_cli_core as config_cli)
(import lint_baseline_cli as baseline)
(import lint_policy_core as lint_policy)
(import package_source_core)
(import stdlib.string)
(import source_text_core as source_text)
(import sym_i64_env)
(import tli_cli_core as tli_cli)
(import test_cli_core as tltest)

;; Parsed lint CLI config: input paths, stdlib roots, whether `--check`
;; enforcing mode was requested (exit non-zero when findings are present), and
;; whether staged migration rules are enabled.
(defenum SelfhostLintConfig
  (File
    lint_svec.Vec
    cli_option.CliCompileOptions
    lint_config.LintCompatibility
    bool)
  (Package
    String
    bool
    cli_option.CliCompileOptions
    lint_config.LintCompatibility
    bool))

(defenum ResultSelfhostLintConfig
  (Ok SelfhostLintConfig baseline.Options)
  (Err String))

(defstruct SelfhostLintInvocation
  (target target_cfg.CompilerTargetCfg)
  (cfgs lint_svec.Vec)
  (debug bool)
  (flat-output bool)
  (baseline i64)
  (policy lint_policy.LintPolicyResolution))

(define (selfhost-lint-default-invocation [flat-output : bool]) : SelfhostLintInvocation
  (SelfhostLintInvocation
    (target_cfg.compiler-target-cfg-host)
    (lint_svec.new)
    false
    flat-output
    0
    (lint_policy.lint-policy-legacy-resolution
      false
      false
      false
      false
      false
      false
      false
      false
      false)))

;: Translate the staged lint switches into the shared typed policy without
;: changing the legacy `--check` enforcement or renderer behavior.
(define (selfhost-lint-compatibility-policy
  [deprecated-string-concat : bool]
  [redundant-function-name : bool]
  [redundant-begin : bool]
  [prefer-dotted-field : bool]
  [name-case : bool]
  [noncanonical-boolean-expression : bool]
  [identical-if-branches : bool]) : lint_policy.LintPolicyResolution
  (lint_policy.lint-policy-legacy-resolution
    deprecated-string-concat
    redundant-function-name
    redundant-begin
    false
    false
    prefer-dotted-field
    name-case
    noncanonical-boolean-expression
    identical-if-branches))

(define (selfhost-lint-language-cfgs [invocation : (& SelfhostLintInvocation)]) : sym_i64_env.SymI64Env
  (compiler_load.compiler-pkg-graph-cfgs
    (target_cfg.clone-compiler-target-cfg (& invocation.target))
    (& invocation.cfgs)
    invocation.debug))

;; Parse the `lint` config from arguments starting at `start`.
(define (lint-cli-options)
  (:cold) : String
  (str_cat.str-cat
    "--generate-baseline <file> --baseline <file> --baseline-root <dir> --baseline-package <name> --baseline-generated <source> --baseline-ratchet <report|stale> --check --deprecated-string-concat --redundant-function-name
     --redundant-begin --manual-result-propagation --covered-match-arm
     --prefer-dotted-field --name-case --noncanonical-boolean-expression
     --identical-if-branches --format <rich|flat> --cfg <name>
     --target <target> --debug|-g|--backtrace --backend-mode <mode> --opt-level <0|1|2|s> -Os --stdlib-root <dir> --extra-tli <file> --manifest-path <file>"
    (cli_option.cli-package-profile-options)))

(define (selfhost-lint-config-from [start : i64] [count : i64]) : ResultSelfhostLintConfig
  (let
    [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
    [args : cli_option.CliArgs
      (cli_option.cli-args "selfhost-lint" (lint-cli-options) start count)]
    [baseline-options (baseline.options)]
    [input-paths : lint_svec.Vec (lint_svec.new)]
    [manifest-path : String ""]
    [has-manifest : bool false]
    [flags (lint_config.lint-compatibility)]
    [flat-output : bool false]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(cli_option.cli-package-profile-option! (&mut options) (&mut args))
          unit]
        [(cli_option.cli-compile-option! (&mut options) (&mut args)) unit]
        [(tli_cli.tli-extra-tli-option!
            (&mut options.paths)
            (&mut args)
            "selfhost-lint")
          (set! options.paths.extra-tli-select-cfg true)]
        [(baseline.option! (&mut baseline-options) (&mut args)) unit]
        [(lint_config.compatibility-option! (&mut flags) (& args.name)) unit]
        [(string.eq args.name "--prefer-dotted-field") unit]
        [(string.eq args.name "--format")
          (let
            [format : String (cli_option.cli-args-value (& args))]
            (cond
              [(string.eq format "flat") (set! flat-output true)]
              [(string.eq format "rich") (set! flat-output false)]
              [else
                (cli_option.cli-args-fail!
                  (&mut args)
                  (str_cat.str-cat
                    "selfhost-lint: unsupported --format "
                    format
                    " (expected rich or flat)"))]))]
        [(string.eq args.name "--manifest-path")
          (if has-manifest
            (cli_option.cli-args-fail!
              (&mut args)
              "selfhost-lint: duplicate --manifest-path")
            (begin
              (set! manifest-path (cli_option.cli-args-value (& args)))
              (set! has-manifest true)))]
        [(cli_option.cli-flag? args.arg)
          (cli_option.cli-args-fail-arg!
            (&mut args)
            "selfhost-lint: unknown flag ")]
        [else
          (lint_svec.push-ref! (&mut input-paths) (string.copy (& args.arg)))]))
    (when
      (not (lint_svec.is-empty? (& input-paths)))
      (cli_option.cli-option-validate-target-cfg! (&mut args) (& options) false))
    (baseline.validate-override! (& baseline-options) (&mut args))
    (set! flags.baseline (baseline.override (& baseline-options)))
    (cond
      [args.failed (Err args.error)]
      [(lint_svec.is-empty? (& input-paths))
        (Ok
          (Package manifest-path has-manifest options flags flat-output)
          baseline-options)]
      [options.has-profile
        (Err (string.copy (& cli_option.cli-package-profile-mode-error)))]
      [has-manifest
        (Err "selfhost-lint: cannot combine input paths with --manifest-path")]
      [else (Ok (File input-paths options flags flat-output) baseline-options)])))

;; Convert a finding to the common diagnostic model. The diagnostic code is
;; deliberately the lint suppression key printed by `lint-allow`.
(define (selfhost-lint-finding-diagnostic
  [path : String]
  [finding : lint_core.LintFinding]) : cdiag.CompilerDiagnostic
  (let
    [fspan : ast.AstSourceSpan finding.span]
    [rule-id : String finding.rule-id]
    [suggestion : String
      (match (& finding.fix)
        [(LintFixUnavailable reason help)
          (if (string.eq reason "must-use-handling")
            (string.copy help)
            (lint_core.lint-rule-suggestion (string.copy (& rule-id))))]
        [_ (lint_core.lint-rule-suggestion (string.copy (& rule-id)))])]
    [coded : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-code
        (&
          (cdiag.compiler-diagnostic-with-level
            (&
              (cdiag.compiler-diagnostic-from-ast-span
                path
                fspan
                finding.message))
            CompilerDiagnosticWarning))
        rule-id)]
    [diagnostic : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-help
        (& (cdiag.compiler-diagnostic-with-category (& coded) "lint"))
        suggestion)]
    (match finding.fix
      [(LintFixAvailable fix)
        (cdiag.compiler-diagnostic-with-fix diagnostic (& fix))]
      [(LintFixUnavailable _ _) diagnostic])))

;; Rich diagnostics are the human-facing default. `--format flat` preserves the
;; historical line-oriented form for scripts and editors that parse it. `source`
;; is the file's text, line-indexed once for all of its findings (#7895).
(define (selfhost-lint-report-finding
  [path : String]
  [source : (& cdiag.CompilerDiagnosticSource)]
  [finding : lint_core.LintFinding]
  [invocation : (& SelfhostLintInvocation)]) : unit
  (let
    [level
      (lint_policy.lint-policy-rule-level
        (& invocation.policy.decisions)
        (& finding.rule-id))]
    [diag (selfhost-lint-finding-diagnostic path finding)]
    (when
      (>= (lint_core.lint-level-rank level) 2)
      (set! diag.level CompilerDiagnosticError))
    (cond
      [(events.machine?)
        (cdiag.compiler-diagnostic-emit-indexed! (& diag) "lint" source)]
      [invocation.flat-output
        (cli_option.cli-tool-write-report
          (str_cat.str-cat (cdiag.compiler-diagnostic-render (& diag)) "\n"))]
      [else
        (cli_option.cli-tool-write-report
          (cdiag.compiler-diagnostic-render-indexed-source (& diag) source))])))

;; Print every finding to stdout; returns the number printed.
;; Findings are stored in discovery order; render backward, newest first, to
;; keep the established output order.
(define (selfhost-lint-print-findings-from
  [path : String]
  [source : (& source cdiag.CompilerDiagnosticSource)]
  [items : lint_core.LintFindings]
  [index : i64]
  [printed : i64]
  [invocation : (& SelfhostLintInvocation)]) : i64
  (if (< index 0)
    printed
    (begin
      (selfhost-lint-report-finding
        (owned_view.compiler-owned-shared-view path)
        source
        (lint_core.lint-findings-ref items index)
        invocation)
      (selfhost-lint-print-findings-from
        path
        source
        items
        (- index 1)
        (+ printed 1)
        invocation))))

(define (selfhost-lint-print-findings
  [path : String]
  [source : String]
  [items : lint_core.LintFindings]
  [invocation : (& SelfhostLintInvocation)]) : i64
  (let
    [indexed : cdiag.CompilerDiagnosticSource
      (cdiag.compiler-diagnostic-source-index source)]
    (selfhost-lint-print-findings-from
      path
      (& indexed)
      (owned_view.compiler-owned-shared-view items)
      (- (lint_core.lint-findings-count items) 1)
      0
      invocation)))

(define (selfhost-lint-form-delim? [source : (& source str)] [idx : i64]) : bool
  (let
    [source-len : i64 (string.string-length source)]
    (if (>= idx source-len)
      true
      (let
        [c : char (string.string-ref source idx)]
        (or (source_text.source-text-space? c) (= c ')'))))))

(define (selfhost-lint-line-start-index
  [source : (& source str)]
  [target-line : i64]) : i64
  (let
    [source-len : i64 (string.string-length source)]
    [idx : i64 0]
    [line : i64 1]
    [start : i64 0]
    (while (and (< idx source-len) (< line target-line))
      (if (= (string.string-ref source idx) '\n')
        (begin
          (+= line 1)
          (set! start (+ idx 1))
          (+= idx 1))
        (+= idx 1)))
    (if (= line target-line)
      start
      source-len)))

(define (selfhost-lint-indexed-line-start
  [source : (& source cdiag.CompilerDiagnosticSource)]
  [line : i64]) : i64
  (if (and (>= line 1) (<= line source.lines))
    (array-ref source.line-starts (- line 1))
    (string.string-length (& source.text))))

(define (selfhost-lint-skip-ws-comments
  [source : (& source str)]
  [idx : i64]
  [n : i64]) : i64
  (let
    [j : i64 idx]
    [done : bool false]
    (while (and (< j n) (not done))
      (let
        [c : char (string.string-ref source j)]
        (cond
          [(source_text.source-text-space? c) (+= j 1)]
          [(= c ';') (set! j (source_text.source-text-skip-line source j n))]
          [else (set! done true)])))
    j))

(define (selfhost-lint-source-form-delim? [c : char]) : bool
  (or
    (source_text.source-text-space? c)
    (= c '(')
    (= c ')')
    (= c '[')
    (= c ']')
    (= c ';')))

(define (selfhost-lint-skip-atom
  [source : (& source str)]
  [idx : i64]
  [n : i64]) : i64
  (let
    [j : i64 idx]
    (while (and
      (< j n)
      (not (selfhost-lint-source-form-delim? (string.string-ref source j))))
      (+= j 1))
    j))

(define (selfhost-lint-skip-source-group
  [source : (& source str)]
  [idx : i64]
  [n : i64]) : i64
  (let
    [j : i64 (+ idx 1)]
    [depth : i64 1]
    [done : bool false]
    (while (and (< j n) (not done))
      (let
        [c : char (string.string-ref source j)]
        (cond
          [(= c ';') (set! j (source_text.source-text-skip-line source j n))]
          [(= c '"') (set! j (source_text.source-text-skip-string source j n))]
          [(= c '\'')
            (set! j (source_text.source-text-skip-char-literal source j n))]
          [(or (= c '(') (= c '['))
            (+= depth 1)
            (+= j 1)]
          [(or (= c ')') (= c ']'))
            (-= depth 1)
            (+= j 1)
            (if (<= depth 0)
              (set! done true)
              unit)]
          [else (+= j 1)])))
    j))

(define (selfhost-lint-skip-source-form
  [source : (& source str)]
  [idx : i64]
  [n : i64]) : i64
  (let
    [j : i64 (selfhost-lint-skip-ws-comments source idx n)]
    (if (>= j n)
      j
      (let
        [c : char (string.string-ref source j)]
        (cond
          [(or (= c '(') (= c '['))
            (selfhost-lint-skip-source-group source j n)]
          [(= c '"') (source_text.source-text-skip-string source j n)]
          [(= c '\'') (source_text.source-text-skip-char-literal source j n)]
          [else (selfhost-lint-skip-atom source j n)])))))

(define (selfhost-lint-begin-source-form-count
  [source : (& source str)]
  [start : i64]) : i64
  (let
    [n : i64 (string.string-length source)]
    [needle : String "(begin"]
    [needle-len : i64 (string.string-length needle)]
    (if (and
      (string.is-string-prefix-at source needle start)
      (selfhost-lint-form-delim? source (+ start needle-len)))
      (let
        [idx : i64 (+ start needle-len)]
        [count : i64 0]
        [done : bool false]
        (while (and (< idx n) (not done))
          (set! idx (selfhost-lint-skip-ws-comments source idx n))
          (if (>= idx n)
            (set! done true)
            (let
              [c : char (string.string-ref source idx)]
              (if (or (= c ')') (= c ']'))
                (set! done true)
                (begin
                  (+= count 1)
                  (set! idx (selfhost-lint-skip-source-form source idx n)))))))
        count)
      1)))

;; Look for a lint-allow directive between line-start and the next newline.
(define (selfhost-lint-line-allows?
  [source : (& source str)]
  [line-start : i64]
  [rule-id : String]) : bool
  (let
    [needle : String (str_cat.str-cat "lint-allow: " rule-id)]
    [source-len : i64 (string.string-length source)]
    [found : bool false]
    [idx : i64 line-start]
    [stop : bool false]
    (while (and (< idx source-len) (not stop))
      (if (= (string.string-ref source idx) '\n')
        (set! stop true)
        (if (string.is-string-prefix-at source needle idx)
          (begin
            (set! found true)
            (set! stop true))
          (+= idx 1))))
    found))

;; A finding is suppressed when the line immediately above its flagged form
;; carries `;; lint-allow: <its-rule-id>`. Findings on line 1 have no line above
;; and cannot be suppressed this way.
(define (selfhost-lint-suppressed?
  [source : (& source str)]
  [finding : lint_core.LintFinding]) : bool
  (let
    [span : ast.AstSourceSpan finding.span]
    [line : i64 (ast.ast-source-span-start-line span)]
    [rule-id : String finding.rule-id]
    (if (<= line 1)
      false
      (selfhost-lint-line-allows?
        source
        (selfhost-lint-line-start-index source (- line 1))
        rule-id))))

(define (selfhost-lint-form-origin?
  [source : (& source str)]
  [start : i64]
  [prefix : (& prefix str)]) : bool
  (and
    (string.is-string-prefix-at source prefix start)
    (selfhost-lint-form-delim? source (+ start (string.string-length prefix)))))

(define (selfhost-lint-path-suffix-at?
  [path : (& path str)]
  [suffix : String]
  [base : i64]) : bool
  (for [index (iterator.range 0 (string.string-length suffix))]
    (let
      [left : char (string.string-ref path (+ base index))]
      [right : char (string.string-ref suffix index)]
      (unless
        (or
          (= left right)
          (and
            (or (= left '/') (= left '\\'))
            (or (= right '/') (= right '\\'))))
        (return false))))
  true)

(define (selfhost-lint-path-suffix? [path : (& path str)] [suffix : String]) : bool
  (let
    [path-len : i64 (string.string-length path)]
    [suffix-len : i64 (string.string-length suffix)]
    [base : i64 (- path-len suffix-len)]
    (and
      (>= base 0)
      (or
        (= base 0)
        (let
          [separator : char (string.string-ref path (- base 1))]
          (or (= separator '/') (= separator '\\'))))
      (selfhost-lint-path-suffix-at? path suffix base))))

;; Audited raw-arena module allowlist. It holds the line established by #6253;
;; #6620 owns classification/migration of the residual entries and should only
;; shrink this exact module set. Deliberate runtime-protocol fixtures stay
;; explicit so a new test or source module cannot silently inherit permission.
(define (selfhost-lint-raw-arena-op-allowlisted? [path : (& path str)]) : bool
  (or
    (selfhost-lint-path-suffix? path "src/compile_cli_core.tl")
    (selfhost-lint-path-suffix? path "src/compiler_ast_types.tl")
    (selfhost-lint-path-suffix? path "src/compiler_backend_tests.tl")
    (selfhost-lint-path-suffix? path "src/compiler_backend.tl")
    ;; The advisory sink owns a lazily allocated payload arena and destroys it
    ;; at the explicit per-job reset boundary.
    (selfhost-lint-path-suffix? path "src/compiler_diagnostic.tl")
    (selfhost-lint-path-suffix? path "src/compiler_driver_core.tl")
    (selfhost-lint-path-suffix? path "src/compiler_driver_smoke_tests.tl")
    (selfhost-lint-path-suffix? path "src/compiler_intern.tl")
    (selfhost-lint-path-suffix? path "src/compiler_ir_types.tl")
    (selfhost-lint-path-suffix? path "src/compiler_load.tl")
    (selfhost-lint-path-suffix? path "src/compiler_lower_tests.tl")
    (selfhost-lint-path-suffix? path "src/compiler_lower.tl")
    (selfhost-lint-path-suffix? path "src/compiler_optimize_tests.tl")
    (selfhost-lint-path-suffix? path "src/compiler_optimize.tl")
    (selfhost-lint-path-suffix? path "src/compiler_semantic_index.tl")
    (selfhost-lint-path-suffix? path "src/compiler_symbols.tl")
    (selfhost-lint-path-suffix? path "src/compiler_typecheck_core.tl")
    (selfhost-lint-path-suffix? path "src/lex.tl")
    (selfhost-lint-path-suffix? path "src/lint_driver_core.tl")
    (selfhost-lint-path-suffix? path "src/lsp_frame_core.tl")
    (selfhost-lint-path-suffix? path "src/read.tl")
    (selfhost-lint-path-suffix? path "src/test_cli_core.tl")
    (selfhost-lint-path-suffix? path "src/tests/compiler_ast_types_smoke.tl")
    (selfhost-lint-path-suffix? path "src/tests/compiler_ir_types_smoke.tl")
    (selfhost-lint-path-suffix?
      path
      "src/tests/compiler_typecheck_core_tests.tl")
    (selfhost-lint-path-suffix?
      path
      "src/tests/compiler_typecheck_list_storage_unit.tl")
    (selfhost-lint-path-suffix? path "src/tlci_loader.tl")
    (selfhost-lint-path-suffix? path "stdlib/arena.tl")
    (selfhost-lint-path-suffix? path "stdlib/tests/arena_atomic_api.tl")
    (selfhost-lint-path-suffix? path "tests/integration/arena_escape_stress.tl")
    (selfhost-lint-path-suffix?
      path
      "tests/integration/arena_growth_stable_handle.tl")
    (selfhost-lint-path-suffix?
      path
      "tests/integration/arena_lazy_singleton_raw_addr_escape.tl")
    (selfhost-lint-path-suffix?
      path
      "tests/integration/arena_poison_clone_survives.tl")
    (selfhost-lint-path-suffix?
      path
      "tests/integration/arena_poison_stale_array_trap.tl")
    (selfhost-lint-path-suffix?
      path
      "tests/integration/arena_pool_context_escape.tl")
    (selfhost-lint-path-suffix?
      path
      "tests/integration/arena_rewind_make_array_zero.tl")
    (selfhost-lint-path-suffix? path "tests/integration/atomic_thread_spawn.tl")
    (selfhost-lint-path-suffix? path "tests/integration/clone_deep_copy.tl")
    (selfhost-lint-path-suffix?
      path
      "tests/integration/clone_dynarray_scalar_bulk.tl")
    (selfhost-lint-path-suffix?
      path
      "tests/integration/compiler_arena_debug.tl")
    (selfhost-lint-path-suffix?
      path
      "tests/integration/make_array_default_reads_zero.tl")
    (selfhost-lint-path-suffix?
      path
      "tests/integration/mem_fill8_runtime_contract.tl")
    (selfhost-lint-path-suffix?
      path
      "tests/integration/region_reset_discard.tl")
    (selfhost-lint-path-suffix?
      path
      "tests/integration/region_reset_invalid_trap.tl")
    (selfhost-lint-path-suffix?
      path
      "tests/integration/region_reset_overflow_retains.tl")
    (selfhost-lint-path-suffix?
      path
      "tests/integration/region_reset_preserve.tl")
    (selfhost-lint-path-suffix? path "tests/integration/region_reset_zero.tl")
    (selfhost-lint-path-suffix? path "tests/integration/sym_i64_env.tl")
    (selfhost-lint-path-suffix?
      path
      "tests/integration/with_escape_clone_out.tl")
    (selfhost-lint-path-suffix?
      path
      "tests/integration/zii_zero_representation.tl")
    (selfhost-lint-path-suffix?
      path
      "tools/embedded-stdlib-tlci/prelude_surface_producer.tl")))

(define (selfhost-lint-forbidden?
  [policy : (& lint_policy.LintPolicyResolution)]
  [rule : (& str)]) : bool
  (match (lint_policy.lint-policy-rule-level (& policy.decisions) rule)
    [(Forbid) true]
    [_ false]))

(define (selfhost-lint-filter-derived-origins-from
  [policy : (& lint_policy.LintPolicyResolution)]
  [source : (& source cdiag.CompilerDiagnosticSource)]
  [items : lint_core.LintFindings]
  [index : i64]
  [raw-arena-allowlisted : bool]
  [out : lint_core.LintFindings]) : lint_core.LintFindings
  (if (>= index items.len)
    out
    (let
      [finding : lint_core.LintFinding
        (lint_core.lint-findings-ref items index)]
      [line : i64 (ast.ast-source-span-start-line finding.span)]
      [col : i64 (ast.ast-source-span-start-col finding.span)]
      [start : i64 (+ (selfhost-lint-indexed-line-start source line) (- col 1))]
      [next : lint_core.LintFindings
        (if (or
          (and
            (> line 0)
            (> col 0)
            (or
              (selfhost-lint-form-origin? (& source.text) start "(cond")
              (selfhost-lint-form-origin? (& source.text) start "(when")
              (selfhost-lint-form-origin? (& source.text) start "(unless")))
          (and
            (string.eq
              (& finding.rule-id)
              (lint_core.lint-rule-single-begin-id))
            (> (selfhost-lint-begin-source-form-count (& source.text) start) 1))
          (and
            (> line 1)
            (selfhost-lint-line-allows?
              (& source.text)
              (selfhost-lint-indexed-line-start source (- line 1))
              (string.copy (& finding.rule-id)))
            (not (selfhost-lint-forbidden? policy (& finding.rule-id))))
          (and
            raw-arena-allowlisted
            (string.eq
              (& finding.rule-id)
              (lint_core.lint-rule-raw-arena-op-id))))
          out
          (lint_core.lint-findings-add finding out))]
      (selfhost-lint-filter-derived-origins-from
        policy
        source
        items
        (+ index 1)
        raw-arena-allowlisted
        next))))

(define (selfhost-lint-findings-have-rule-from?
  [items : lint_core.LintFindings]
  [rule-id : String]) : bool
  (for [index
    (iterator.range
      0
      (lint_core.lint-findings-count
        (owned_view.compiler-owned-shared-view items)))]
    (when
      (string.eq (lint_core.lint-findings-ref items index).rule-id rule-id)
      (return true)))
  false)

(define (selfhost-lint-filter-derived-origins
  [policy : (& lint_policy.LintPolicyResolution)]
  [path : (& path str)]
  [source : String]
  [items : lint_core.LintFindings]) : lint_core.LintFindings
  (if (= items.len 0)
    items
    (let
      [raw-arena-allowlisted : bool
        (and
          (selfhost-lint-findings-have-rule-from?
            (owned_view.compiler-owned-shared-view items)
            (lint_core.lint-rule-raw-arena-op-id))
          (selfhost-lint-raw-arena-op-allowlisted? path))]
      [indexed : cdiag.CompilerDiagnosticSource
        (cdiag.compiler-diagnostic-source-index source)]
      (selfhost-lint-filter-derived-origins-from
        policy
        (& indexed)
        items
        0
        raw-arena-allowlisted
        (lint_core.lint-findings-empty)))))

;; `(import m.item)` parses like the dotted module path `m.item`; the loader
;; tells them apart by resolving it. Selected items are rewritten to the
;; loader's classification, so the unused-import rule counts their bare uses.
;; An import the loader cannot resolve keeps its parsed form.
(defenum SelfhostLintMaybeImport
  (No)
  (Some ast.AstDecl))

(define (selfhost-lint-selected-item-import
  [importer-path : String]
  [import-root : String]
  [stdlib-roots : lint_svec.Vec]
  [decl : ast.AstDecl]) : SelfhostLintMaybeImport
  (match decl
    [(Import decl-meta (Spec (Module) import-path expected alias span))
      (match (compiler_load.compiler-load-resolve-import-spec-with-roots-classified
        importer-path
        import-root
        (Module)
        (owned_view.compiler-owned-shared-view import-path)
        expected
        alias
        (& stdlib-roots))
        [(Ok resolved)
          (match resolved.kind
            [(ModuleItem _)
              (Some
                (Import
                  decl-meta
                  (Spec
                    resolved.kind
                    import-path
                    resolved.expected-module
                    resolved.alias
                    span)))]
            [_ No])]
        [_ No])]
    [_ No]))

(define (selfhost-lint-program-with-selected-items
  [path : (& path str)]
  [stdlib-roots : lint_svec.Vec]
  [program : ast.AstProgram]) : ast.AstProgram
  (match (owned_view.compiler-owned-shared-view program)
    [(Program decls-box)
      (let
        [decls : ast.AstDeclList (ast.ast-decl-list-box-shared-view decls-box)]
        [importer-path : String (string.copy path)]
        [import-root : String (compiler_load.compiler-load-dirname path)]
        [n : i64 (ast.ast-decl-list-len (& decls))]
        [out : ast.AstDeclList (ast.ast-decl-list-with-capacity n)]
        [rewritten : bool false]
        (for [index (iterator.range 0 n)]
          (let
            [decl : ast.AstDecl (ast.ast-decl-list-ref (& decls) index)]
            (match (selfhost-lint-selected-item-import
              (owned_view.compiler-owned-shared-view importer-path)
              (owned_view.compiler-owned-shared-view import-root)
              (owned_view.compiler-owned-shared-view stdlib-roots)
              (owned_view.compiler-owned-shared-view decl))
              [(Some item-import)
                (ast.ast-decl-list-push (&mut out) item-import)
                (set! rewritten true)]
              [(No) (ast.ast-decl-list-push (&mut out) decl)])))
        (if rewritten
          (ast.ast-program out)
          program))]))

(define (selfhost-lint-inactive-child
  [form : reader.SpannedSexpr]
  [size : i64]
  [cfgs : sym_i64_env.SymI64Env]) : i64
  (when
    (or (= size 3) (= size 4))
    (match (reader.spanned-sexpr-view form)
      [(List (slice (Sym head _) pred & _) _)
        (when
          (and
            (=
              (ci.intern-syntax-id-value head)
              (cbi.compiler-builtin-ctfe "cfg"))
            (not
              (and (= size 4) (parser.compiler-cfg-predicate-union? cfgs pred))))
          (match (parser.compiler-cfg-eval cfgs pred)
            [(Ok enabled)
              (return
                (if enabled
                  3
                  2))]
            [_ unit]))]
      [_ unit]))
  -1)

(define (selfhost-lint-inactive-branches!
  [form : reader.SpannedSexpr]
  [cfgs : sym_i64_env.SymI64Env]
  [inactive : (&mut lint_spans.Vec)]) : unit
  (match form
    [(or (List start size _) (BracketList start size _))
      (let
        [hidden (selfhost-lint-inactive-child form size cfgs)]
        (for [i (iterator.range 0 size)]
          (let
            [child (reader.sp-node-get (+ start i))]
            (if (= i hidden)
              (lint_spans.push-ref!
                inactive
                (parser.ast-source-span-from-source-span
                  (reader.spanned-sexpr-span child)))
              (selfhost-lint-inactive-branches! child cfgs inactive)))))]
    [_ unit]))

(define (selfhost-lint-token-rule? [rule : (& str)]) : bool
  (or
    (string.eq rule "redundant-begin")
    (string.eq rule "deprecated-string-concat")))

(define (selfhost-lint-inactive-span?
  [inactive : (& lint_spans.Vec)]
  [span : ast.AstSourceSpan]) : bool
  ;; Traversal emits disjoint branches in source order. Only the last branch
  ;; starting at or before this finding can contain it.
  (let
    [lo : i64 0]
    [hi inactive.len]
    (while (< lo hi)
      (let
        [mid (+ lo (/ (- hi lo) 2))]
        (if (semantic.compiler-semantic-fact-span-before?
          span
          (array-ref inactive.slots mid))
          (set! hi mid)
          (set! lo (+ mid 1)))))
    (and
      (> lo 0)
      (semantic.compiler-semantic-fact-span-contains?
        (array-ref inactive.slots (- lo 1))
        span))))

;; AST rules already see the selected program. The two token scans retain
;; physical source coordinates for edits, including text discarded by cfg.
(define (selfhost-lint-active-findings
  [source : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [items : lint_core.LintFindings]) : lint_core.LintFindings
  (unless (and (> items.len 0) (string.contains source "cfg")) (return items))
  (let
    [token-finding false]
    (for [i (iterator.range 0 items.len)]
      (when
        (selfhost-lint-token-rule? (& (array-ref items.slots i).rule-id))
        (set! token-finding true)
        (break)))
    (unless token-finding (return items)))
  (let
    [inactive (lint_spans.new)]
    [dispatch (parser.parse-ast-program-dispatch-with-cfg cfgs)]
    (match (parser.compiler-parse-spanned-result-with-cfg source cfgs)
      [(Ok toks)
        (let
          [cur : (__tl_dyn-array i64) (__tl_make-array i64 1)]
          (set! (array-ref cur 0) 0)
          (while (!= (reader.peek-spanned-tag (& toks) (& cur)) (token.tag-end))
            (let
              [mark (reader.sp-node-pool-len)]
              (match (reader.form-spanned-result (& toks) (&mut cur))
                [(Ok form)
                  (selfhost-lint-inactive-branches!
                    form
                    dispatch
                    (&mut inactive))]
                [(Err _)
                  (reader.sp-node-pool-truncate! mark)
                  (break)])
              (reader.sp-node-pool-truncate! mark))))]
      [_ unit])
    (when (= inactive.len 0) (return items))
    (let
      [active (lint_core.lint-findings-empty)]
      (for [i (iterator.range 0 items.len)]
        (let
          [finding (lint_core.lint-findings-ref items i)]
          (unless
            (and
              (selfhost-lint-token-rule? (& finding.rule-id))
              (selfhost-lint-inactive-span? (& inactive) finding.span))
            (set! active (lint_core.lint-findings-add finding active)))))
      active)))

(define (selfhost-lint-program-findings-with-policy
  [path : (& path str)]
  [source : String]
  [parsed : ast.AstProgram]
  [stdlib-roots : lint_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [policy : (& lint_policy.LintPolicyResolution)]) : lint_core.LintFindings
  (match (selfhost-lint-program-with-selected-items path stdlib-roots parsed)
    [(Program decls-box)
      (let
        [decls : ast.AstDeclList (ast.ast-decl-list-box-shared-view decls-box)]
        [deprecated-enabled
          (lint_policy.lint-policy-rule-enabled?
            policy
            "deprecated-string-concat")]
        [redundant-enabled
          (lint_policy.lint-policy-rule-enabled?
            policy
            "redundant-function-name")]
        [redundant-begin-enabled
          (lint_policy.lint-policy-rule-enabled? policy "redundant-begin")]
        [name-case-enabled
          (or
            (lint_policy.lint-policy-rule-enabled? policy "global-name-case")
            (lint_policy.lint-policy-rule-enabled? policy "function-name-case")
            (lint_policy.lint-policy-rule-enabled? policy "local-name-case")
            (lint_policy.lint-policy-rule-enabled? policy "type-name-case"))]
        [boolean-enabled
          (lint_policy.lint-policy-rule-enabled?
            policy
            "noncanonical-boolean-expression")]
        [identical-if-enabled
          (lint_policy.lint-policy-rule-enabled? policy "identical-if-branches")]
        [base : lint_core.LintFindings
          (lint_core.lint-program-with-source-options
            (owned_view.compiler-owned-shared-view source)
            (ast.ast-program (owned_view.compiler-owned-shared-view decls))
            (lint_core.lint-default-ladder-threshold)
            deprecated-enabled
            name-case-enabled)]
        [with-if-forms : lint_core.LintFindings
          (if (or boolean-enabled identical-if-enabled)
            (lint_core.lint-boolean-if-forms-in-decls
              (& source)
              (& decls)
              (&
                (lint_core.LintBooleanIfOptions
                  boolean-enabled
                  identical-if-enabled
                  selfhost-lint-if-branches-equal?))
              base)
            base)]
        [with-redundant : lint_core.LintFindings
          (if redundant-enabled
            (lint_core.lint-redundant-function-names-in-program
              (owned_view.compiler-owned-shared-view source)
              (ast.ast-program decls)
              with-if-forms)
            with-if-forms)]
        [with-begin : lint_core.LintFindings
          (if redundant-begin-enabled
            (lint_core.lint-redundant-begin-scan
              (owned_view.compiler-owned-shared-view source)
              with-redundant)
            with-redundant)]
        [active
          (if (or deprecated-enabled redundant-begin-enabled)
            (selfhost-lint-active-findings (& source) cfgs with-begin)
            with-begin)]
        (selfhost-lint-filter-derived-origins policy path source active))]))

;: Structural equality of two `if` branches for `identical-if-branches`:
;: spans are ignored; names, literals, types and shape must match.
(define (selfhost-lint-if-branches-equal? [then-id : i64] [else-id : i64]) : bool
  (ctfe.ctfe-expr-eq
    (& (ast.ast-node-get then-id))
    (& (ast.ast-node-get else-id))))

(define (selfhost-lint-findings-append-from
  [src : lint_core.LintFindings]
  [index : i64]
  [out : lint_core.LintFindings]) : lint_core.LintFindings
  (if (>=
    index
    (lint_core.lint-findings-count (owned_view.compiler-owned-shared-view src)))
    out
    (selfhost-lint-findings-append-from
      (owned_view.compiler-owned-shared-view src)
      (+ index 1)
      (lint_core.lint-findings-add (lint_core.lint-findings-ref src index) out))))

(define (selfhost-lint-findings-append
  [left : lint_core.LintFindings]
  [right : lint_core.LintFindings]) : lint_core.LintFindings
  (selfhost-lint-findings-append-from right 0 left))

(defstruct SelfhostLintUnsafeSurfaceName
  (name String)
  (requires-unsafe bool))

;; Append-only and read front to back: contiguous slots with a doubling push.
(defstruct SelfhostLintUnsafeSurfaceNames
  (slots (__tl_dyn-array SelfhostLintUnsafeSurfaceName))
  (len i64))

(define (selfhost-lint-unsafe-surface-names-empty) : SelfhostLintUnsafeSurfaceNames
  (SelfhostLintUnsafeSurfaceNames
    (__tl_make-array SelfhostLintUnsafeSurfaceName 8)
    0))

(define (selfhost-lint-unsafe-surface-names-add
  [fact : SelfhostLintUnsafeSurfaceName]
  [names : SelfhostLintUnsafeSurfaceNames]) : SelfhostLintUnsafeSurfaceNames
  (let
    [cells : (__tl_dyn-array SelfhostLintUnsafeSurfaceName) names.slots]
    [n : i64 names.len]
    (if (< n (array-length cells))
      unit
      (let
        [bigger : (__tl_dyn-array SelfhostLintUnsafeSurfaceName)
          (__tl_make-array SelfhostLintUnsafeSurfaceName (* n 2))]
        (for [index (iterator.range 0 n)]
          (set!
            (array-ref bigger index)
            (owned_view.compiler-owned-element-view cells index)))
        (set! cells bigger)))
    (set! (array-ref cells n) fact)
    (SelfhostLintUnsafeSurfaceNames cells (+ n 1))))

(defstruct SelfhostLintUnsafeSurfaceCacheEntry
  (path String)
  (valid bool)
  (names SelfhostLintUnsafeSurfaceNames))

(defstruct SelfhostLintUnsafeSurfaceCache
  (slots (__tl_dyn-array SelfhostLintUnsafeSurfaceCacheEntry))
  (len i64))

(defenum SelfhostLintUnsafeSurfaceLookup
  (Miss)
  (Hit bool SelfhostLintUnsafeSurfaceNames))

(define (selfhost-lint-unsafe-surface-cache-empty) : SelfhostLintUnsafeSurfaceCache
  (SelfhostLintUnsafeSurfaceCache
    (__tl_make-array SelfhostLintUnsafeSurfaceCacheEntry 8)
    0))

(define selfhost-lint-unsafe-surface-cache : SelfhostLintUnsafeSurfaceCache
  (selfhost-lint-unsafe-surface-cache-empty))

(define (selfhost-lint-unsafe-surface-cache-entry [index : i64]) : SelfhostLintUnsafeSurfaceCacheEntry
  (unsafe
    (ptr-read
      (ptr-offset
        (__tl_array-data
          (__tl-project-field selfhost-lint-unsafe-surface-cache slots))
        index))))

;; The cache arena is the explicit batch's outer arena. Entries copy only path,
;; declaration/module names and safety bits out of each file scratch; no AST nodes,
;; signatures, or pool-backed lists survive their owner arena.
(define selfhost-lint-unsafe-surface-cache-arena : i64
  0)
(define selfhost-lint-unsafe-surface-parse-count : i64
  0)
(define selfhost-lint-unsafe-surface-hit-count : i64
  0)
(define selfhost-lint-unused-unsafe-fallback-file-count : i64
  0)
(define selfhost-lint-unused-unsafe-surface-required-count : i64
  0)
(define selfhost-lint-unused-unsafe-surface-unused-count : i64
  0)
(define selfhost-lint-unused-unsafe-surface-unknown-count : i64
  0)

;; Status-bearing file/package callers consume this before their scratch arena
;; is reset; findings-only source callers keep their existing API.
(define selfhost-lint-typed-error : String
  "")

(define (selfhost-lint-unsafe-surface-cache-reset!) : unit
  (set!
    selfhost-lint-unsafe-surface-cache
    (selfhost-lint-unsafe-surface-cache-empty))
  (set! selfhost-lint-unsafe-surface-cache-arena (arena.tl_arena_current))
  (set! selfhost-lint-unsafe-surface-parse-count 0)
  (set! selfhost-lint-unsafe-surface-hit-count 0)
  (set! selfhost-lint-unused-unsafe-fallback-file-count 0)
  (set! selfhost-lint-unused-unsafe-surface-required-count 0)
  (set! selfhost-lint-unused-unsafe-surface-unused-count 0)
  (set! selfhost-lint-unused-unsafe-surface-unknown-count 0))

(define (selfhost-lint-unsafe-surface-cache-release!) : unit
  (set!
    selfhost-lint-unsafe-surface-cache
    (selfhost-lint-unsafe-surface-cache-empty))
  (set! selfhost-lint-unsafe-surface-cache-arena 0))

(define (selfhost-lint-unsafe-surface-cache-ensure!) : unit
  (if (= selfhost-lint-unsafe-surface-cache-arena 0)
    (selfhost-lint-unsafe-surface-cache-reset!)
    unit))

;; Paths are stored at most once (only the miss path stores), so a front-to-back
;; scan finds the one entry for a path.
(define (selfhost-lint-unsafe-surface-cache-lookup [path : String]) : SelfhostLintUnsafeSurfaceLookup
  (let
    [n : i64 (__tl-project-field selfhost-lint-unsafe-surface-cache len)]
    [index : i64 0]
    (while (and
      (< index n)
      (not
        (string.eq
          (__tl-project-field
            (selfhost-lint-unsafe-surface-cache-entry index)
            path)
          path)))
      (+= index 1))
    (if (< index n)
      (let
        [entry : SelfhostLintUnsafeSurfaceCacheEntry
          (selfhost-lint-unsafe-surface-cache-entry index)]
        (Hit entry.valid entry.names))
      (Miss))))

(define (selfhost-lint-unsafe-surface-value-kind?
  [kind : compiler_load.CompilerLoadSurfaceDeclKind]) : bool
  (match kind
    [(or (CompilerLoadSurfaceFunction) (CompilerLoadSurfaceExtern)
         (CompilerLoadSurfaceStruct) (CompilerLoadSurfaceEnum)
         (CompilerLoadSurfaceDispatch))
      true]
    [_ false]))

(define (selfhost-lint-unsafe-surface-struct?
  [kind : compiler_load.CompilerLoadSurfaceDeclKind]) : bool
  (match kind
    [(CompilerLoadSurfaceStruct) true]
    [_ false]))

(define (selfhost-lint-unsafe-surface-copy-decls
  [decls : compiler_load.CompilerLoadSurfaceDeclList]
  [root-module : i64]
  [out : SelfhostLintUnsafeSurfaceNames]) : SelfhostLintUnsafeSurfaceNames
  (let
    [result : SelfhostLintUnsafeSurfaceNames out]
    (for [index
      (iterator.range
        0
        (compiler_load.compiler-load-surface-decl-list-count decls))]
      (let
        [decl : compiler_load.CompilerLoadSurfaceDecl
          (compiler_load.compiler-load-surface-decl-list-at decls index)]
        (if (and
          (= decl.module root-module)
          (not decl.has-generated-meta)
          (selfhost-lint-unsafe-surface-value-kind? decl.kind))
          (set!
            result
            (selfhost-lint-unsafe-surface-names-add
              (SelfhostLintUnsafeSurfaceName
                (string.copy (ci.intern-str decl.name))
                decl.was-unsafe)
              result))
          unit)))
    result))

(define (selfhost-lint-unsafe-surface-cache-push!
  [entry : SelfhostLintUnsafeSurfaceCacheEntry]) : unit
  (let
    [n : i64 (__tl-project-field selfhost-lint-unsafe-surface-cache len)]
    (if (<
      n
      (array-length
        (__tl-project-field selfhost-lint-unsafe-surface-cache slots)))
      unit
      (let
        [bigger : (__tl_dyn-array SelfhostLintUnsafeSurfaceCacheEntry)
          (__tl_make-array SelfhostLintUnsafeSurfaceCacheEntry (* n 2))]
        (for [index (iterator.range 0 n)]
          (set!
            (array-ref bigger index)
            (selfhost-lint-unsafe-surface-cache-entry index)))
        (__tl-project-set-field selfhost-lint-unsafe-surface-cache slots bigger)))
    (set!
      (array-ref
        (__tl-project-field selfhost-lint-unsafe-surface-cache slots)
        n)
      entry)
    (__tl-project-set-field selfhost-lint-unsafe-surface-cache len (+ n 1))))

(define (selfhost-lint-unsafe-surface-cache-store-summary!
  [path : (& path str)]
  [summary : compiler_load.CompilerLoadSurfaceSummary]) : unit
  (in-arena
    (unsafe
      (arena.from-raw-handle selfhost-lint-unsafe-surface-cache-arena))
    (selfhost-lint-unsafe-surface-cache-push!
      (SelfhostLintUnsafeSurfaceCacheEntry
        (string.copy path)
        true
        (selfhost-lint-unsafe-surface-copy-decls
          summary.decls
          summary.declaration-module-id
          (selfhost-lint-unsafe-surface-names-empty))))))

(define (selfhost-lint-unsafe-surface-cache-store-invalid!
  [path : (& path str)]) : unit
  (in-arena
    (unsafe
      (arena.from-raw-handle selfhost-lint-unsafe-surface-cache-arena))
    (selfhost-lint-unsafe-surface-cache-push!
      (SelfhostLintUnsafeSurfaceCacheEntry
        (string.copy path)
        false
        (selfhost-lint-unsafe-surface-names-empty)))))

(define (selfhost-lint-unsafe-surface-cache-load!
  [path : String]
  [cfgs : sym_i64_env.SymI64Env]) : SelfhostLintUnsafeSurfaceLookup
  (let
    [normalized : String (compiler_load.compiler-load-normalize-path path)]
    (match (selfhost-lint-unsafe-surface-cache-lookup
      (owned_view.compiler-owned-shared-view normalized))
      [(Hit valid names)
        (+= selfhost-lint-unsafe-surface-hit-count 1)
        (Hit valid names)]
      [(Miss)
        (+= selfhost-lint-unsafe-surface-parse-count 1)
        ;; Explicit file/package linting installs a growable pool context that
        ;; can safely own a second parse. Pure source helpers use the legacy
        ;; active pool, so leave their imports Unknown and use typed fallback.
        (if (and
          (ast.ast-node-pool-compat-context-active?)
          (io.file-exists? (owned_view.compiler-owned-shared-view normalized)))
          (match (parser.parse-ast-source-diagnostic-with-cfg-and-pools
            (owned_view.compiler-owned-shared-view normalized)
            (& (cli_option.cli-tool-read-source (& normalized)))
            cfgs
            (ast.ast-node-pool-compat-context-current))
            [(Ok program)
              (match (compiler_load.compiler-load-surface-summary-build
                (& normalized)
                0
                ""
                (& program)
                0
                true)
                [(Ok summary)
                  (selfhost-lint-unsafe-surface-cache-store-summary!
                    normalized
                    summary)]
                [(Err _)
                  (selfhost-lint-unsafe-surface-cache-store-invalid! normalized)])]
            [(Err _)
              (selfhost-lint-unsafe-surface-cache-store-invalid! normalized)])
          (selfhost-lint-unsafe-surface-cache-store-invalid! normalized))
        (selfhost-lint-unsafe-surface-cache-lookup normalized)])))

(define (selfhost-lint-unsafe-surface-import-alias
  [import-edge : (& import-edge compiler_load.CompilerLoadSurfaceImport)]) : String
  ;; The alias text stays owned by the import edge; return a copy.
  (match import-edge.alias
    [(CompilerLoadSurfaceSomeString alias) (string.copy (& alias))]
    [(CompilerLoadSurfaceNoString)
      (match import-edge.default-alias
        [(CompilerLoadSurfaceSomeString alias) (string.copy (& alias))]
        [(CompilerLoadSurfaceNoString) ""])]))

(define (selfhost-lint-unsafe-surface-add-names!
  [alias : String]
  [names : SelfhostLintUnsafeSurfaceNames]) : unit
  (let
    [n : i64 names.len]
    (for [index (iterator.range 0 n)]
      (let
        [fact : SelfhostLintUnsafeSurfaceName
          (owned_view.compiler-owned-array-element-shared-view
            names.slots
            index)]
        (lint_core.lint-unused-unsafe-classifier-add-exact-name!
          (str_cat.str-cat
            (owned_view.compiler-owned-shared-view alias)
            "."
            (owned_view.compiler-owned-shared-view fact.name))
          fact.requires-unsafe)
        (lint_core.lint-unused-unsafe-classifier-add-exact-name!
          (str_cat.str-cat
            (owned_view.compiler-owned-shared-view alias)
            "/"
            fact.name)
          fact.requires-unsafe)))))

(define (selfhost-lint-unsafe-surface-add-local-decls!
  [decls : compiler_load.CompilerLoadSurfaceDeclList]
  [root-module : i64]) : unit
  (for [index
    (iterator.range
      0
      (compiler_load.compiler-load-surface-decl-list-count decls))]
    (let
      [decl : compiler_load.CompilerLoadSurfaceDecl
        (compiler_load.compiler-load-surface-decl-list-at decls index)]
      (if (and
        (= decl.module root-module)
        (not decl.has-generated-meta)
        (selfhost-lint-unsafe-surface-value-kind? decl.kind)
        ;; A moduleless entry has no canonical nominal identity in this
        ;; surface summary. Leave its constructors Unknown for typed
        ;; fallback rather than assert that they are safe.
        (or
          decl.was-unsafe
          (not (selfhost-lint-unsafe-surface-struct? decl.kind))
          (not (= root-module 0))))
        (lint_core.lint-unused-unsafe-classifier-add-exact-name!
          (string.copy (ci.intern-str decl.name))
          decl.was-unsafe)
        unit)
      ;; A top-level declaration can shadow an import alias. Only qualified
      ;; references consult this root blocker, so unqualified local facts
      ;; remain usable.
      (if (not decl.has-generated-meta)
        (lint_core.lint-unused-unsafe-classifier-add-unknown-root!
          (string.copy (ci.intern-str decl.name)))
        unit))))

(define (selfhost-lint-unsafe-surface-resolve-import
  [path : String]
  [stdlib-roots : lint_svec.Vec]
  [import-edge : compiler_load.CompilerLoadSurfaceImport]) : compiler_load.ResultPkgResolve
  (match import-edge.kind
    [(CompilerLoadSurfaceImportModule)
      (compiler_load.compiler-load-resolve-module-import-with-roots
        (& path)
        (compiler_load.compiler-load-dirname path)
        (& import-edge.import-path)
        (& stdlib-roots))]
    [_ (Err "lint: macro import surface is not static")]))

(define (selfhost-lint-unsafe-surface-prepare-imports!
  [path : String]
  [stdlib-roots : lint_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [imports : compiler_load.CompilerLoadSurfaceImportList]) : unit
  (for [index
    (iterator.range
      0
      (compiler_load.compiler-load-surface-import-list-count imports))]
    (let
      [import-edge : compiler_load.CompilerLoadSurfaceImport
        (compiler_load.compiler-load-surface-import-list-at imports index)]
      [alias : String (selfhost-lint-unsafe-surface-import-alias import-edge)]
      (if (string.eq alias "")
        unit
        (match (selfhost-lint-unsafe-surface-resolve-import
          (owned_view.compiler-owned-shared-view path)
          (owned_view.compiler-owned-shared-view stdlib-roots)
          (owned_view.compiler-owned-shared-view import-edge))
          [(or (Err _) (ManifestError _)) unit]
          [(Ok resolved)
            (match (selfhost-lint-unsafe-surface-cache-load! resolved cfgs)
              [(Miss) unit]
              [(Hit valid names)
                (if valid
                  (selfhost-lint-unsafe-surface-add-names! alias names)
                  unit)])])))))

(define (selfhost-lint-unsafe-surface-prepare!
  [path : String]
  [program : ast.AstProgram]
  [stdlib-roots : lint_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]) : unit
  (selfhost-lint-unsafe-surface-cache-ensure!)
  (lint_core.lint-unused-unsafe-classifier-reset!)
  (match (compiler_load.compiler-load-surface-summary-build
    (& path)
    0
    ""
    (& program)
    0
    false)
    [(Err _) unit]
    [(Ok summary)
      (selfhost-lint-unsafe-surface-add-local-decls!
        summary.decls
        summary.declaration-module-id)
      (selfhost-lint-unsafe-surface-prepare-imports!
        path
        stdlib-roots
        cfgs
        summary.imports)])
  (lint_core.lint-unused-unsafe-classifier-enable!))

(define (selfhost-lint-unused-unsafe-findings-from
  [state : tc.TcUnusedUnsafeState]
  [path : (& path str)]
  [index : i64]
  [out : lint_core.LintFindings]) : lint_core.LintFindings
  (if (>= index (tc.tc-unused-unsafe-block-count state))
    out
    (let
      [next : lint_core.LintFindings
        (if (and
          (not (tc.tc-unused-unsafe-block-used? state index))
          (string.eq (tc.tc-unused-unsafe-block-path state index) path))
          (lint_core.lint-findings-add
            (lint_core.lint-unused-unsafe-finding
              (tc.tc-unused-unsafe-block-span state index))
            out)
          out)]
      (selfhost-lint-unused-unsafe-findings-from state path (+ index 1) next))))

(defenum SelfhostLintCheckContext
  (FileContext)
  (PackageContext
    String
    compiler_load.CompilerPkgDeps
    cli_option.CliCompileOptions))

(defstruct SelfhostLintMustUseFinding
  (rule-id String)
  (message String)
  (concrete-type String)
  (path String)
  (span ast.AstSourceSpan)
  (provenance semantic.CompilerSemanticFactProvenance)
  (help semantic.CompilerSemanticMustUse))

(defenum SelfhostLintMaybeMustUseFinding
  (Missing)
  (Found SelfhostLintMustUseFinding))

(define (selfhost-lint-must-use-finding
  [fact : (& semantic.CompilerSemanticExpressionFact)]) : SelfhostLintMaybeMustUseFinding
  (if (and
    (= fact.expression fact.report-expression)
    (semantic.compiler-semantic-fact-editable? fact)
    (match (& fact.value-use)
      [(Discarded) true]
      [_ false])
    (match (& fact.must-use)
      [(Unmarked) false]
      [_ true]))
    (Found
      (SelfhostLintMustUseFinding
        (lint_core.lint-rule-unused-must-use-value-id)
        (str_cat.str-cat
          "unused must-use value of type "
          (string.copy (& fact.must-use-type)))
        (string.copy (& fact.must-use-type))
        (string.copy (& fact.path))
        (ast.AstSourceSpan
          fact.span.start-line
          fact.span.start-col
          fact.span.end-line
          fact.span.end-col)
        (semantic.clone-compiler-semantic-fact-provenance (& fact.provenance))
        (match (& fact.must-use)
          [(Unmarked) Unmarked]
          [(Marked) Marked]
          [(Result) Result]
          [(Propagate) Propagate])))
    Missing))

(define (selfhost-lint-must-use-to-finding
  [finding : SelfhostLintMustUseFinding]) : lint_core.LintFinding
  (lint_core.LintFinding
    ""
    finding.message
    finding.rule-id
    0
    finding.span
    (lint_core.LintFixUnavailable
      "must-use-handling"
      (match finding.help
        [(or (Unmarked) (Marked))
          (lint_core.lint-rule-unused-must-use-value-suggestion)]
        [(Result) "match the result or bind it to an underscore-prefixed name"]
        [(Propagate)
          "propagate the failure with try, match the result, or bind it to an underscore-prefixed name"]))))

(defstruct SelfhostLintMustUseBatch
  (owner arena.Arena)
  (path String)
  (findings lint_core.LintFindings)
  (baseline-file i64)
  (propagation lint_manual_result.ManualResultScan)
  (coverage lint_match_coverage.CoverageScan))

(define (selfhost-lint-collect-must-use!
  [address : i64]
  [facts : (& facts semantic.CompilerSemanticFacts)]) : unit
  (let
    [batch : (MutPtr SelfhostLintMustUseBatch)
      (unsafe
        (int->ptr (cast address : u64) : (MutPtr SelfhostLintMustUseBatch)))]
    [state : SelfhostLintMustUseBatch
      (unsafe
        (ptr-read (ptr-cast batch : (Ptr SelfhostLintMustUseBatch))))]
    [owner : arena.Arena
      (unsafe
        (arena.from-raw-handle (arena.raw-handle state.owner)))]
    [resolutions
      (baseline.resolutions facts (& state.path) (!= state.baseline-file 0))]
    [candidates
      (baseline.binding-candidates state.baseline-file facts (& state.path))]
    [findings : lint_core.LintFindings state.findings]
    (in-arena
      owner
      (for [index
        (iterator.range
          0
          (semantic.compiler-semantic-facts-expression-count facts))]
        (match (semantic.compiler-semantic-facts-expression-at facts index)
          [(semantic.CompilerSemanticFactLookup.Found fact)
            (match (selfhost-lint-must-use-finding (& fact))
              [(Found finding)
                (when
                  (string.eq (& finding.path) (& state.path))
                  (when
                    (!= state.baseline-file 0)
                    (baseline.record-semantic!
                      state.baseline-file
                      facts
                      (& fact)
                      (& resolutions)
                      (& candidates)))
                  (set!
                    findings
                    (lint_core.lint-findings-add
                      (selfhost-lint-must-use-to-finding finding)
                      findings)))]
              [(Missing) unit])]
          [(semantic.CompilerSemanticFactLookup.Missing) unit]))
      (when
        state.propagation.enabled
        (set!
          findings
          (lint_manual_result.manual-result-collect
            facts
            (& state.path)
            (& state.propagation)
            findings)))
      (when
        state.coverage.enabled
        (set!
          findings
          (lint_match_coverage.coverage-collect
            facts
            (& state.coverage)
            findings))))
    (unsafe
      (set! (deref batch).findings findings))))

(define (selfhost-lint-package-check-graph
  [cfgs : sym_i64_env.SymI64Env]
  [options : (& cli_option.CliCompileOptions)]) : compiler_check_core.CompilerCheckPackageGraph
  (compiler_check_core.compiler-check-package-graph
    (compiler_load.compiler-pkg-graph-cfgs
      (compiler_check_core.compiler-check-target-from-cfgs cfgs)
      (& options.cfgs)
      options.debug)
    (lint_svec.clone-vec (& options.stdlib-roots))))

(define (selfhost-lint-check-source
  [path : String]
  [source : String]
  [stdlib-roots : lint_svec.Vec]
  [context : (& SelfhostLintCheckContext)]
  [cfgs : sym_i64_env.SymI64Env]
  [job-state : tc.TcJobState]) : compiler_check_core.ResultCompilerCheck
  (match context
    [(FileContext)
      (compiler_check_core.compiler-check-source-with-roots-and-cfg-and-job-state
        path
        source
        stdlib-roots
        cfgs
        job-state)]
    [(PackageContext manifest-dir deps graph-options)
      (compiler_check_core.compiler-check-package-source-prepared
        path
        source
        stdlib-roots
        (string.copy manifest-dir)
        (compiler_load.clone-compiler-pkg-deps deps)
        cfgs
        (& (selfhost-lint-package-check-graph cfgs graph-options))
        job-state
        cdiag.compiler-error-budget-default
        compiler_check_core.CompilerCheckPreparation.Unchanged)]))

(define (selfhost-lint-extra-tli-error
  [diagnostics : (& cdiag.CompilerDiagnosticList)]) : String
  (when
    (compiler_load.compiler-load-invocation-extra-tli-candidates?)
    (for [index
      (iterator.range 0 (cdiag.compiler-diagnostic-list-count diagnostics))]
      (let
        [diag : cdiag.CompilerDiagnostic
          (cdiag.compiler-diagnostic-list-get diagnostics index)]
        [message (& diag.message)]
        (when
          (or
            (string.is-string-prefix-at
              message
              (& compiler_load.compiler-load-tli-hydration-error-prefix)
              0)
            (string.is-string-prefix-at message "typecheck: prebuilt macro " 0)
            (string.is-string-prefix-at message "extra tli: " 0))
          (return (cdiag.compiler-diagnostic-render-tool-source (& diag)))))))
  "")

(define (selfhost-lint-typed-findings
  [path : String]
  [source : String]
  [stdlib-roots : lint_svec.Vec]
  [context : (& SelfhostLintCheckContext)]
  [cfgs : sym_i64_env.SymI64Env]
  [track-unsafe? : bool]
  [track-must-use? : bool]) : lint_core.LintFindings
  (selfhost-lint-typed-findings-for-baseline
    path
    source
    stdlib-roots
    context
    cfgs
    track-unsafe?
    track-must-use?
    (&
      (selfhost-lint-compatibility-policy
        false
        false
        false
        false
        false
        false
        false))
    0
    (lint_manual_result.manual-result-scan-disabled)
    (lint_match_coverage.coverage-scan-disabled)))

(define (selfhost-lint-typed-findings-for-baseline
  [path : String]
  [source : String]
  [stdlib-roots : lint_svec.Vec]
  [context : (& SelfhostLintCheckContext)]
  [cfgs : sym_i64_env.SymI64Env]
  [track-unsafe? : bool]
  [track-must-use? : bool]
  [policy : (& lint_policy.LintPolicyResolution)]
  [baseline-file : i64]
  [propagation : lint_manual_result.ManualResultScan]
  [coverage : lint_match_coverage.CoverageScan]) : lint_core.LintFindings
  (let
    [job-state : tc.TcJobState (tc.tc-job-state-new)]
    [propagation-ranges : (__tl_dyn-array i64)
      (lint_manual_result.manual-result-ranges (& propagation))]
    [coverage-positions : (__tl_dyn-array i64)
      (lint_match_coverage.coverage-positions (& coverage))]
    [unused-unsafe : tc.TcUnusedUnsafeState
      (tc.tc-job-state-unused-unsafe job-state)]
    (set! selfhost-lint-typed-error "")
    (when
      track-unsafe?
      (tc.tc-unused-unsafe-tracking-reset! unused-unsafe (string.copy (& path))))
    (let
      [lint-pool-active? : bool (ast.ast-node-pool-compat-context-active?)]
      [lint-pools : ast.AstNodePoolContext
        (ast.ast-node-pool-compat-context-current)]
      [batch : (__tl_dyn-array SelfhostLintMustUseBatch)
        (__tl_make-array
          (SelfhostLintMustUseBatch
            (arena.current)
            (string.copy (& path))
            (lint_core.lint-findings-empty)
            baseline-file
            propagation
            coverage))]
      (when lint-pool-active? (ast.ast-node-pool-compat-context-clear!))
      (let
        [checked : compiler_check_core.ResultCompilerCheck
          (if track-must-use?
            (let
              [preparation : compiler_check_core.CompilerCheckPreparation
                (if (parser.compiler-cfg-enabled? cfgs (ci.intern "test"))
                  (compiler_check_core.CompilerCheckPreparation.Prepare
                    tltest.tltest-prepare-check-program)
                  compiler_check_core.CompilerCheckPreparation.Unchanged)]
              [owner : arena.Arena (arena.make)]
              [result : compiler_check_core.ResultCompilerCheck
                (semantic.compiler-check-semantic-request
                  (semantic.CompilerSemanticCheckRequest
                    (match context
                      [(FileContext)
                        (compiler_check_core.CompilerSemanticCheckInput.PreparedSource
                          (string.copy (& path))
                          (string.copy (& source))
                          preparation)]
                      [(PackageContext manifest-dir deps graph-options)
                        (compiler_check_core.CompilerSemanticCheckInput.PreparedPackageSource
                          (string.copy (& path))
                          (string.copy (& source))
                          (string.copy manifest-dir)
                          (compiler_load.clone-compiler-pkg-deps deps)
                          (selfhost-lint-package-check-graph cfgs graph-options)
                          preparation)])
                    stdlib-roots
                    cfgs
                    job-state
                    (unsafe
                      (arena.from-raw-handle (arena.raw-handle owner)))
                    (baseline.generated? baseline-file)
                    (= baseline-file 0)
                    propagation-ranges
                    coverage-positions
                    (unsafe
                      (cast (ptr->int (__tl_array-data batch)) : i64))
                    selfhost-lint-collect-must-use!))]
              (arena.destroy-safe! owner)
              result)
            (selfhost-lint-check-source
              (string.copy (& path))
              (string.copy (& source))
              stdlib-roots
              context
              cfgs
              job-state))]
        [must-use : lint_core.LintFindings
          (selfhost-lint-filter-derived-origins
            policy
            (string.copy (& path))
            (string.copy (& source))
            (replace!
              (array-ref batch 0)
              (SelfhostLintMustUseBatch
                (arena.current)
                ""
                (lint_core.lint-findings-empty)
                0
                (lint_manual_result.manual-result-scan-disabled)
                (lint_match_coverage.coverage-scan-disabled))).findings)]
        [findings : lint_core.LintFindings
          (match checked
            [(Ok _ _)
              (let
                [unused-findings : lint_core.LintFindings
                  (selfhost-lint-unused-unsafe-findings-from
                    unused-unsafe
                    path
                    0
                    (lint_core.lint-findings-empty))]
                [findings : lint_core.LintFindings
                  (selfhost-lint-filter-derived-origins
                    policy
                    path
                    source
                    unused-findings)]
                (selfhost-lint-findings-append findings must-use))]
            [(Err diag _)
              (let
                [tli-error : String
                  (selfhost-lint-extra-tli-error (& (deref diag)))]
                (set!
                  selfhost-lint-typed-error
                  (if (and
                    (string.eq (& tli-error) "")
                    (or track-unsafe? (!= baseline-file 0)))
                    (let
                      [first
                        (cdiag.compiler-diagnostic-list-first (deref diag))]
                      (cdiag.compiler-diagnostic-render-tool-source (& first)))
                    tli-error))
                (when
                  (and
                    (events.machine?)
                    (not (string.eq selfhost-lint-typed-error "")))
                  (compiler_driver_core.compiler-driver-emit-diagnostics!
                    (& (deref diag))))
                must-use)])]
        (tc.tc-unused-unsafe-tracking-clear! unused-unsafe)
        (tc.tc-job-state-retire-owned-storage! job-state)
        (when
          lint-pool-active?
          (unsafe
            (ast.ast-node-pool-compat-context-use! lint-pools)))
        findings))))

(define (selfhost-lint-source-unused-unsafe-findings
  [path : String]
  [source : String]
  [program : ast.AstProgram]
  [stdlib-roots : lint_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]) : lint_core.LintFindings
  (if (lint_core.lint-program-has-unused-unsafe-candidate? program)
    (begin
      (+= selfhost-lint-unused-unsafe-fallback-file-count 1)
      (selfhost-lint-typed-findings
        path
        source
        stdlib-roots
        (& (FileContext))
        cfgs
        true
        false))
    (lint_core.lint-findings-empty)))

(define (selfhost-lint-findings-without-unused-unsafe-from
  [items : lint_core.LintFindings]
  [index : i64]
  [out : lint_core.LintFindings]) : lint_core.LintFindings
  (if (>=
    index
    (lint_core.lint-findings-count
      (owned_view.compiler-owned-shared-view items)))
    out
    (let
      [finding : lint_core.LintFinding
        (lint_core.lint-findings-ref items index)]
      [next : lint_core.LintFindings
        (if (string.eq finding.rule-id (lint_core.lint-rule-unused-unsafe-id))
          out
          (lint_core.lint-findings-add finding out))]
      (selfhost-lint-findings-without-unused-unsafe-from items (+ index 1) next))))

(define (selfhost-lint-findings-without-unused-unsafe
  [items : lint_core.LintFindings]) : lint_core.LintFindings
  (selfhost-lint-findings-without-unused-unsafe-from
    items
    0
    (lint_core.lint-findings-empty)))

;; Typing decides an unsafe block the classifier cannot; a file with `test`
;; declarations is typed as its tests are built, with `test` enabled.
(define (selfhost-lint-typed-cfgs
  [cfgs : sym_i64_env.SymI64Env]
  [program : (& program ast.AstProgram)]) : sym_i64_env.SymI64Env
  (match program
    [(Program decls-box)
      (let
        [decls : (& program ast.AstDeclList) (& (deref decls-box))]
        [tests : bool false]
        (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
          (match (ast.ast-decl-list-ref-borrowed decls index)
            [(Test _ _ _ _)
              (set! tests true)
              (break)]
            [_ unit]))
        (if tests
          (parser.compiler-cfg-enable cfgs "test")
          cfgs))]))

(define (selfhost-lint-program-and-typed-findings
  [path : String]
  [source : String]
  [program : ast.AstProgram]
  [stdlib-roots : lint_svec.Vec]
  [context : (& SelfhostLintCheckContext)]
  [cfgs : sym_i64_env.SymI64Env]
  [deprecated-string-concat : bool]
  [redundant-function-name : bool]
  [redundant-begin : bool]
  [prefer-dotted-field : bool]
  [name-case : bool]
  [noncanonical-boolean-expression : bool]
  [identical-if-branches : bool]) : lint_core.LintFindings
  (selfhost-lint-program-and-typed-findings-for-baseline
    path
    source
    program
    stdlib-roots
    context
    cfgs
    (&
      (selfhost-lint-compatibility-policy
        deprecated-string-concat
        redundant-function-name
        redundant-begin
        prefer-dotted-field
        name-case
        noncanonical-boolean-expression
        identical-if-branches))
    0))

(define (selfhost-lint-program-and-typed-findings-for-baseline
  [path : String]
  [source : String]
  [program : ast.AstProgram]
  [stdlib-roots : lint_svec.Vec]
  [context : (& SelfhostLintCheckContext)]
  [cfgs : sym_i64_env.SymI64Env]
  [policy : (& lint_policy.LintPolicyResolution)]
  [baseline-file : i64]) : lint_core.LintFindings
  (set! selfhost-lint-typed-error "")
  (if (lint_policy.lint-policy-rule-enabled? policy "unused-unsafe")
    (selfhost-lint-unsafe-surface-prepare!
      (owned_view.compiler-owned-shared-view path)
      (owned_view.compiler-owned-shared-view program)
      (owned_view.compiler-owned-shared-view stdlib-roots)
      cfgs)
    (lint_core.lint-unused-unsafe-classifier-reset!))
  (let
    [typed-cfgs : sym_i64_env.SymI64Env
      (selfhost-lint-typed-cfgs
        (sym_i64_env.sym-i64-shared-view (& cfgs))
        (& program))]
    [manual-result-propagation? : bool
      (lint_policy.lint-policy-rule-enabled? policy "manual-result-propagation")]
    ;; Collected from this lint parse before its pools are cleared for the
    ;; one checked typecheck; empty and allocation-free when the rule is off.
    [propagation : lint_manual_result.ManualResultScan
      (if manual-result-propagation?
        (lint_manual_result.manual-result-scan-program (& program))
        (lint_manual_result.manual-result-scan-disabled))]
    [covered-match-arm? : bool
      (lint_policy.lint-policy-rule-enabled? policy "covered-match-arm")]
    ;; The same contract as `propagation`: empty when the rule is off.
    [coverage : lint_match_coverage.CoverageScan
      (if covered-match-arm?
        (lint_match_coverage.coverage-scan-program (& program))
        (lint_match_coverage.coverage-scan-disabled))]
    [ordinary : lint_core.LintFindings
      (selfhost-lint-program-findings-with-policy
        path
        (owned_view.compiler-owned-shared-view source)
        program
        (owned_view.compiler-owned-shared-view stdlib-roots)
        cfgs
        policy)]
    [unknown-count : i64
      (lint_core.lint-unused-unsafe-classifier-unknown-count)]
    [required-count : i64
      (lint_core.lint-unused-unsafe-classifier-required-count)]
    [unused-count : i64 (lint_core.lint-unused-unsafe-classifier-unused-count)]
    [must-use? : bool
      (lint_policy.lint-policy-rule-enabled? policy "unused-must-use-value")]
    [typed
      : lint_core.LintFindings
      ;; Validate every baseline input before publication, including policies
      ;; which disable both semantic collectors.
      (if (or
        must-use?
        manual-result-propagation?
        covered-match-arm?
        (> unknown-count 0)
        (!= baseline-file 0))
        (let
          [cfg-snapshot : cfg_core.CompilerCfgSnapshot
            (cfg_core.compiler-cfg-snapshot-from-env typed-cfgs)]
          [verified-stdlib-roots : lint_svec.Vec
            (compiler_load.compiler-load-session-stdlib-roots-snapshot)]
          ;; Phase-1 parsing and `selfhost-lint-unsafe-surface-prepare!` intern
          ;; symbols that vary with cross-file cache hits/misses. Reset the
          ;; interner to the session floor before typed checking so each file
          ;; checks against a clean, order-independent intern table while
          ;; keeping batch caches warm and preserving stdlib roots verified for
          ;; this file during import resolution.
          (compiler_check_core.compiler-check-reset-interns!)
          (cbi.compiler-builtin-initialize-for-parse!)
          (compiler_load.compiler-load-session-restore-stdlib-roots!
            (& verified-stdlib-roots))
          (selfhost-lint-typed-findings-for-baseline
            path
            source
            stdlib-roots
            context
            (cfg_core.compiler-cfg-snapshot-to-env (& cfg-snapshot))
            (> unknown-count 0)
            (or must-use? manual-result-propagation? covered-match-arm?)
            policy
            baseline-file
            propagation
            coverage))
        (lint_core.lint-findings-empty))]
    [base : lint_core.LintFindings
      (if (> unknown-count 0)
        (selfhost-lint-findings-without-unused-unsafe ordinary)
        ordinary)]
    (+= selfhost-lint-unused-unsafe-surface-required-count required-count)
    (+= selfhost-lint-unused-unsafe-surface-unused-count unused-count)
    (+= selfhost-lint-unused-unsafe-surface-unknown-count unknown-count)
    (if (> unknown-count 0)
      (+= selfhost-lint-unused-unsafe-fallback-file-count 1)
      unit)
    (lint_core.lint-unused-unsafe-classifier-disable!)
    (selfhost-lint-findings-append base typed)))

(define (selfhost-lint-source-with-roots-and-all-options-with-cfg
  [path : String]
  [source : String]
  [stdlib-roots : lint_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [deprecated-string-concat : bool]
  [redundant-function-name : bool]
  [redundant-begin : bool]
  [prefer-dotted-field : bool]
  [name-case : bool]
  [noncanonical-boolean-expression : bool]
  [identical-if-branches : bool]) : lint_core.LintFindings
  ;; LSP/source-mode callers commonly run in a destroyable request arena.
  ;; Never let a prior request's compact cache survive into the next one;
  ;; explicit file/package batches reset once in their outer batch arena.
  (set! selfhost-lint-typed-error "")
  (selfhost-lint-unsafe-surface-cache-reset!)
  (lint_core.lint-unused-unsafe-classifier-reset!)
  (let
    [findings : lint_core.LintFindings
      (match (parser.parse-ast-source-diagnostic-with-cfg
        (owned_view.compiler-owned-shared-view path)
        (& source)
        cfgs)
        [(Ok program)
          (let
            [ordinary : lint_core.LintFindings
              (selfhost-lint-program-findings-with-policy
                path
                (owned_view.compiler-owned-shared-view source)
                (owned_view.compiler-owned-shared-view program)
                (owned_view.compiler-owned-shared-view stdlib-roots)
                cfgs
                (&
                  (selfhost-lint-compatibility-policy
                    deprecated-string-concat
                    redundant-function-name
                    redundant-begin
                    prefer-dotted-field
                    name-case
                    noncanonical-boolean-expression
                    identical-if-branches)))]
            (selfhost-lint-findings-append
              ordinary
              (selfhost-lint-source-unused-unsafe-findings
                path
                source
                program
                stdlib-roots
                cfgs)))]
        [(Err _) (lint_core.lint-findings-empty)])]
    ;; Preserve diagnostic counters, but leave no cache pointer into the
    ;; caller's request arena after returning its findings.
    (selfhost-lint-unsafe-surface-cache-release!)
    findings))

(define (selfhost-lint-source-with-roots-and-cfg
  [path : String]
  [source : String]
  [stdlib-roots : lint_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]) : lint_core.LintFindings
  (selfhost-lint-source-with-roots-and-all-options-with-cfg
    path
    source
    stdlib-roots
    cfgs
    false
    false
    false
    false
    false
    false
    false))

;; Package-level dead-code linting records top-level declarations as graph nodes.
;; Library packages expose every top-level declaration as API roots. Binary
;; packages report declarations unreachable from entry/test/generated roots.
(defstruct SelfhostLintDeadDecl
  (path String)
  (name String)
  (key String)
  (span ast.AstSourceSpan)
  (refs lint_svec.Vec)
  (root bool)
  (reportable bool))

(defstruct SelfhostLintDeadDecls
  (slots (__tl_dyn-array SelfhostLintDeadDecl))
  (len i64))

(define (clone-selfhost-lint-dead-decl [value : (& value SelfhostLintDeadDecl)]) : SelfhostLintDeadDecl
  (SelfhostLintDeadDecl
    (string.copy (& value.path))
    (string.copy (& value.name))
    (string.copy (& value.key))
    (ast.AstSourceSpan
      value.span.start-line
      value.span.start-col
      value.span.end-line
      value.span.end-col)
    (lint_svec.clone-vec (& value.refs))
    value.root
    value.reportable))

(define (clone-selfhost-lint-dead-decls
  [value : (& value SelfhostLintDeadDecls)]) : SelfhostLintDeadDecls
  (let
    [count : i64 value.len]
    [dst : (__tl_dyn-array SelfhostLintDeadDecl)
      (__tl_make-array SelfhostLintDeadDecl count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref dst index)
        (clone-selfhost-lint-dead-decl (& (array-ref value.slots index)))))
    (SelfhostLintDeadDecls dst count)))

(defstruct SelfhostLintDeadSourceSet
  (sources lint_svec.Vec)
  (root-sources lint_svec.Vec)
  (reportable-sources lint_svec.Vec)
  (explicit-roots lint_svec.Vec))

(defenum ResultSelfhostLintSource
  (Ok String)
  (Err (Box cdiag.CompilerDiagnostic)))

(define (selfhost-lint-read-source [path : (& str)]) : ResultSelfhostLintSource
  (match (io.try-read-file path)
    [(OkIoBytes contents) (Ok (byte_buf.to-string contents))]
    [(ErrIoBytes error)
      (unless (events.machine?) (cli_option.cli-tool-panic-read error))
      (Err
        (box
          (cdiag.compiler-diagnostic-tool
            (ToolRead)
            (cdiag.compiler-diagnostic-simple
              (string.copy path)
              0
              0
              (io.error-message error)))))]))

(define (selfhost-lint-report-source-error
  [diag : (& cdiag.CompilerDiagnostic)]) : i64
  (if (events.machine?)
    (compiler_driver_core.compiler-driver-emit-diagnostic! diag)
    (io.print-error (cdiag.compiler-diagnostic-render-tool-source diag)))
  (match (cdiag.compiler-diagnostic-code diag)
    [(CompilerDiagnosticSomeString code)
      (if (string.eq code (cdiag.compiler-diagnostic-tool-code (ToolRead)).code)
        134
        1)]
    [(CompilerDiagnosticNoString) 1]))

(defenum ResultSelfhostLintDeadSourceList
  (Ok lint_svec.Vec)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultSelfhostLintDeadImportList
  (Ok lint_svec.Vec)
  (Err (Box cdiag.CompilerDiagnostic)))

(define (clone-result-selfhost-lint-dead-import-list
  [value : (& value ResultSelfhostLintDeadImportList)]) : ResultSelfhostLintDeadImportList
  (match value
    [(Ok items) (Ok (lint_svec.clone-vec items))]
    [(Err diag) (Err (box (cdiag.clone-compiler-diagnostic (& (deref diag)))))]))

(defenum ResultSelfhostLintDeadSources
  (Ok SelfhostLintDeadSourceSet)
  (Err (Box cdiag.CompilerDiagnostic)))

(defstruct SelfhostLintDeadScan
  (forbid bool)
  (decls SelfhostLintDeadDecls)
  (roots lint_svec.Vec))

(define (clone-selfhost-lint-dead-scan [value : (& value SelfhostLintDeadScan)]) : SelfhostLintDeadScan
  (SelfhostLintDeadScan
    value.forbid
    (clone-selfhost-lint-dead-decls (& value.decls))
    (lint_svec.clone-vec (& value.roots))))

(define selfhost-lint-dead-import-aliases : sym_i64_env.SymI64Env
  (sym_i64_env.sym-i64-empty))

(define (selfhost-lint-package-dead-cfgs-base
  [invocation : (& SelfhostLintInvocation)]) : sym_i64_env.SymI64Env
  ;; Package reachability models the configurations built by the shipped
  ;; bootstrap and the repository's compiler instrumentation gates. Keep this
  ;; list explicit: arbitrary caller cfgs must stay inactive rather than
  ;; turning conditional implementation details into API.
  (parser.compiler-cfg-union
    (parser.compiler-cfg-enable
      (parser.compiler-cfg-enable
        (parser.compiler-cfg-enable
          (selfhost-lint-language-cfgs invocation)
          "test")
        "embedded-stdlib-tlci")
      "compiler-build-identity")
    "compile-profile"))

(define (selfhost-lint-package-dead-cfgs
  [invocation : (& SelfhostLintInvocation)]) : sym_i64_env.SymI64Env
  (parser.compiler-cfg-union
    (selfhost-lint-package-dead-cfgs-base invocation)
    "compile-profile-summary"))

(define (selfhost-lint-dead-decls-slots [items : SelfhostLintDeadDecls]) : (__tl_dyn-array
    SelfhostLintDeadDecl)
  items.slots)

(define (selfhost-lint-dead-decls-count
  [items : (& items SelfhostLintDeadDecls)]) : i64
  items.len)

(define (selfhost-lint-dead-decls-capacity [items : SelfhostLintDeadDecls]) : i64
  (array-length (selfhost-lint-dead-decls-slots items)))

(define (selfhost-lint-dead-decls-with-capacity [capacity : i64]) : SelfhostLintDeadDecls
  (let
    [cap : i64
      (if (< capacity 1)
        1
        capacity)]
    (SelfhostLintDeadDecls (__tl_make-array SelfhostLintDeadDecl cap) 0)))

(define (selfhost-lint-dead-decls-empty) : SelfhostLintDeadDecls
  (selfhost-lint-dead-decls-with-capacity 8))

(define (selfhost-lint-dead-decls-copy-range
  [dst : (&mut dst (__tl_dyn-array SelfhostLintDeadDecl))]
  [src : (__tl_dyn-array SelfhostLintDeadDecl)]
  [index : i64]
  [count : i64]) : unit
  (unless
    (>= index count)
    (set!
      (array-ref dst index)
      (owned_view.compiler-owned-element-view src index))
    (selfhost-lint-dead-decls-copy-range dst src (+ index 1) count)))

(define (selfhost-lint-dead-decls-grow [items : SelfhostLintDeadDecls]) : SelfhostLintDeadDecls
  (let
    [n : i64 (selfhost-lint-dead-decls-count items)]
    [cap : i64
      (selfhost-lint-dead-decls-capacity
        (owned_view.compiler-owned-shared-view items))]
    [new-cap : i64
      (if (< cap 1)
        1
        (* cap 2))]
    [bigger : (__tl_dyn-array SelfhostLintDeadDecl)
      (__tl_make-array SelfhostLintDeadDecl new-cap)]
    (selfhost-lint-dead-decls-copy-range
      (&mut bigger)
      (selfhost-lint-dead-decls-slots items)
      0
      n)
    (SelfhostLintDeadDecls bigger n)))

(define (selfhost-lint-dead-decls-add
  [decl : SelfhostLintDeadDecl]
  [items : SelfhostLintDeadDecls]) : SelfhostLintDeadDecls
  (if (<
    (selfhost-lint-dead-decls-count items)
    (selfhost-lint-dead-decls-capacity
      (owned_view.compiler-owned-shared-view items)))
    (let
      [slots : (__tl_dyn-array SelfhostLintDeadDecl)
        (selfhost-lint-dead-decls-slots
          (owned_view.compiler-owned-shared-view items))]
      [n : i64 (selfhost-lint-dead-decls-count items)]
      (set! (array-ref slots n) decl)
      (SelfhostLintDeadDecls slots (+ n 1)))
    (selfhost-lint-dead-decls-add decl (selfhost-lint-dead-decls-grow items))))

(define (selfhost-lint-dead-decls-ref
  [items : (& items SelfhostLintDeadDecls)]
  [index : i64]) : SelfhostLintDeadDecl
  (let
    [items : SelfhostLintDeadDecls
      (owned_view.compiler-owned-reference-shared-view items)]
    (owned_view.compiler-owned-element-view
      (selfhost-lint-dead-decls-slots
        (owned_view.compiler-owned-shared-view items))
      index)))

(define (selfhost-lint-dead-decls-set
  [items : SelfhostLintDeadDecls]
  [index : i64]
  [decl : SelfhostLintDeadDecl]) : SelfhostLintDeadDecls
  (set!
    (array-ref
      (selfhost-lint-dead-decls-slots
        (owned_view.compiler-owned-shared-view items))
      index)
    decl)
  items)

(define (selfhost-lint-dead-root-add [roots : lint_svec.Vec] [name : String]) : lint_svec.Vec
  (if (lint_svec.contains?
    (& roots)
    (owned_view.compiler-owned-shared-view name))
    roots
    (let
      [next-roots : lint_svec.Vec roots]
      (lint_svec.push-ref! (&mut next-roots) name)
      next-roots)))

(define (selfhost-lint-dead-root-add!
  [roots : (&mut roots lint_svec.Vec)]
  [name : String]) : unit
  (if (lint_svec.contains?
    (& roots)
    (owned_view.compiler-owned-shared-view name))
    unit
    (lint_svec.push-ref! roots name)))

(define (selfhost-lint-dead-scan-add-decl
  [scan : SelfhostLintDeadScan]
  [decl : SelfhostLintDeadDecl]) : SelfhostLintDeadScan
  (set! scan.decls (selfhost-lint-dead-decls-add decl scan.decls))
  scan)

(define (selfhost-lint-dead-scan-add-root
  [scan : SelfhostLintDeadScan]
  [name : String]) : SelfhostLintDeadScan
  (set! scan.roots (selfhost-lint-dead-root-add scan.roots name))
  scan)

(define (selfhost-lint-dead-scan-add-roots-from
  [scan : SelfhostLintDeadScan]
  [roots : lint_svec.Vec]
  [index : i64]) : SelfhostLintDeadScan
  (if (>= index (lint_svec.len (& roots)))
    scan
    (selfhost-lint-dead-scan-add-roots-from
      (selfhost-lint-dead-scan-add-root scan (lint_svec.get (& roots) index ""))
      roots
      (+ index 1))))

(define (selfhost-lint-dead-scan-add-roots
  [scan : SelfhostLintDeadScan]
  [roots : lint_svec.Vec]) : SelfhostLintDeadScan
  (selfhost-lint-dead-scan-add-roots-from scan roots 0))

(define (selfhost-lint-dead-module-key [module : String] [name : String]) : String
  (if (= (string.string-length module) 0)
    name
    (str_cat.str-cat module "/" name)))

(define (selfhost-lint-dead-default-module-from-path [path : String]) : String
  (parser.parse-ast-dotted-import-default-alias
    (& (compiler_load.compiler-load-canonical-module-id-from-path path))))

(define (selfhost-lint-dead-qualified-ref-prefix) : String
  "\nselfhost-lint-dead-qualified-ref\n")

(define (selfhost-lint-dead-qualified-ref [key : String] [fallback : String]) : String
  (str_cat.str-cat (selfhost-lint-dead-qualified-ref-prefix) key "\n" fallback))

(define (selfhost-lint-dead-qualified-ref? [ref : (& ref str)]) : bool
  (string.is-string-prefix-at ref (selfhost-lint-dead-qualified-ref-prefix) 0))

(define (selfhost-lint-dead-qualified-ref-separator [ref : (& ref str)]) : i64
  (string.index-of-byte
    ref
    (string.string-length (selfhost-lint-dead-qualified-ref-prefix))
    (cast '\n' : u8)))

(define (selfhost-lint-dead-qualified-ref-key [ref : (& ref str)]) : String
  (let
    [start : i64
      (string.string-length (selfhost-lint-dead-qualified-ref-prefix))]
    [sep : i64 (selfhost-lint-dead-qualified-ref-separator ref)]
    (if (< sep start)
      ""
      (string.substring ref start (- sep start)))))

(define (selfhost-lint-dead-qualified-ref-fallback [ref : (& ref str)]) : String
  (let
    [sep : i64 (selfhost-lint-dead-qualified-ref-separator ref)]
    [name-len : i64 (string.string-length ref)]
    (if (or (< sep 0) (>= (+ sep 1) name-len))
      ""
      (string.substring ref (+ sep 1) (- name-len (+ sep 1))))))

(define (selfhost-lint-dead-source-root-prefix) : String
  "\nselfhost-lint-dead-source-root\n")

(define (selfhost-lint-dead-source-root [path : (& path str)] [name : String]) : String
  (str_cat.str-cat
    (selfhost-lint-dead-source-root-prefix)
    (compiler_load.compiler-load-normalize-path path)
    "\n"
    name))

(define (selfhost-lint-dead-source-root? [root : (& root str)]) : bool
  (string.is-string-prefix-at root (selfhost-lint-dead-source-root-prefix) 0))

(define (selfhost-lint-dead-source-root-separator [root : (& root str)]) : i64
  (string.index-of-byte
    root
    (string.string-length (selfhost-lint-dead-source-root-prefix))
    (cast '\n' : u8)))

(define (selfhost-lint-dead-source-root-path [root : (& root str)]) : String
  (let
    [start : i64 (string.string-length (selfhost-lint-dead-source-root-prefix))]
    [sep : i64 (selfhost-lint-dead-source-root-separator root)]
    (if (< sep start)
      ""
      (string.substring root start (- sep start)))))

(define (selfhost-lint-dead-source-root-name [root : (& root str)]) : String
  (let
    [sep : i64 (selfhost-lint-dead-source-root-separator root)]
    [n : i64 (string.string-length root)]
    (if (or (< sep 0) (>= (+ sep 1) n))
      ""
      (string.substring root (+ sep 1) (- n (+ sep 1))))))

(define (selfhost-lint-dead-local-ref [module : String] [ref : String]) : String
  (if (selfhost-lint-dead-qualified-ref? ref)
    ref
    (if (= (string.string-length module) 0)
      ref
      (selfhost-lint-dead-qualified-ref
        (selfhost-lint-dead-module-key
          module
          (owned_view.compiler-owned-shared-view ref))
        ref))))

(define (selfhost-lint-dead-localize-refs-from
  [module : String]
  [refs : (& refs lint_svec.Vec)]
  [index : i64]
  [out : lint_svec.Vec]) : lint_svec.Vec
  (if (>= index (lint_svec.len (& refs)))
    out
    (selfhost-lint-dead-localize-refs-from
      (owned_view.compiler-owned-shared-view module)
      refs
      (+ index 1)
      (selfhost-lint-dead-ref-add-raw
        out
        (selfhost-lint-dead-local-ref module (lint_svec.get (& refs) index ""))))))

(define (selfhost-lint-dead-localize-refs
  [module : String]
  [refs : lint_svec.Vec]) : lint_svec.Vec
  (if (= (string.string-length module) 0)
    refs
    (selfhost-lint-dead-localize-refs-from module refs 0 (lint_svec.new))))

(define (selfhost-lint-dead-ref-add-raw [refs : lint_svec.Vec] [name : String]) : lint_svec.Vec
  (if (lint_svec.contains?
    (& refs)
    (owned_view.compiler-owned-shared-view name))
    refs
    (let
      [next-refs : lint_svec.Vec refs]
      (lint_svec.push-ref! (&mut next-refs) name)
      next-refs)))

(define (selfhost-lint-dead-last-dot-from
  [name : (& name str)]
  [last-dot : i64]) : i64
  (for [index (iterator.range 0 (string.string-length name))]
    (set!
      last-dot
      (if (= (string.string-ref name index) '.')
        index
        last-dot)))
  last-dot)

(define (selfhost-lint-dead-last-dot [name : (& name str)]) : i64
  (selfhost-lint-dead-last-dot-from name (- 0 1)))

(define (selfhost-lint-dead-ref-add [refs : lint_svec.Vec] [name : String]) : lint_svec.Vec
  (let
    [last-dot : i64 (selfhost-lint-dead-last-dot name)]
    [name-len : i64 (string.string-length name)]
    (if (and (>= last-dot 0) (< (+ last-dot 1) name-len))
      (let
        [member-start : i64 (+ last-dot 1)]
        [member : String
          (string.substring name member-start (- name-len member-start))]
        [import-aliases : sym_i64_env.SymI64Env
          selfhost-lint-dead-import-aliases]
        [target : i64
          (sym_i64_env.sym-i64-lookup-id-or
            import-aliases
            (ci.intern-source-slice name 0 last-dot)
            -1)]
        [module : String
          (if (< target 0)
            (string.substring name 0 last-dot)
            (ci.intern-str target))]
        (selfhost-lint-dead-ref-add-raw
          refs
          (selfhost-lint-dead-qualified-ref
            (selfhost-lint-dead-module-key
              module
              (owned_view.compiler-owned-shared-view member))
            member)))
      (selfhost-lint-dead-ref-add-raw refs name))))

(define (selfhost-lint-dead-expr-span [expr-id : i64]) : ast.AstSourceSpan
  (if (< (ast.ast-expr-span-wrapper-inner expr-id) 0)
    (lint_core.lint-no-span)
    (match (ast.ast-expr-view-span expr-id)
      [(Some span) span]
      [(No) (lint_core.lint-no-span)])))

(define (selfhost-lint-dead-find-prefix-from
  [source : (& source str)]
  [needle : (& needle str)]
  [idx : i64]) : i64
  (let
    [source-len : i64 (string.string-length source)]
    [found : i64 (- 0 1)]
    [i : i64 idx]
    (while (and (< found 0) (< i source-len))
      (if (string.is-string-prefix-at source needle i)
        (set! found i)
        (+= i 1)))
    found))

(define (selfhost-lint-dead-find-name-prefix-from
  [source : (& source str)]
  [needle : String]
  [idx : i64]) : i64
  (let
    [found : i64 (selfhost-lint-dead-find-prefix-from source needle idx)]
    (if (< found 0)
      found
      (if (selfhost-lint-form-delim?
        source
        (+ found (string.string-length needle)))
        found
        (selfhost-lint-dead-find-name-prefix-from source needle (+ found 1))))))

(define (selfhost-lint-dead-index-line [source : (& source str)] [target : i64]) : i64
  (let
    [line : i64 1]
    (for [i (iterator.range 0 target)]
      (if (= (string.string-ref source i) '\n')
        (+= line 1)
        unit))
    line))

(define (selfhost-lint-dead-index-col [source : (& source str)] [target : i64]) : i64
  (let
    [col : i64 1]
    (for [i (iterator.range 0 target)]
      (if (= (string.string-ref source i) '\n')
        (set! col 1)
        (+= col 1)))
    col))

(define (selfhost-lint-dead-index-span
  [source : (& source str)]
  [idx : i64]
  [fallback : ast.AstSourceSpan]) : ast.AstSourceSpan
  (if (< idx 0)
    fallback
    (let
      [line : i64 (selfhost-lint-dead-index-line source idx)]
      [col : i64 (selfhost-lint-dead-index-col source idx)]
      (ast.ast-source-span line col line (+ col 1)))))

(define (selfhost-lint-dead-decl-span
  [source : (& source str)]
  [name : String]
  [body-span : ast.AstSourceSpan]) : ast.AstSourceSpan
  (let
    [fn-needle : String
      (str_cat.str-cat "(define (" (owned_view.compiler-owned-shared-view name))]
    [fn-idx : i64 (selfhost-lint-dead-find-name-prefix-from source fn-needle 0)]
    (if (>= fn-idx 0)
      (selfhost-lint-dead-index-span source fn-idx body-span)
      (selfhost-lint-dead-index-span
        source
        (selfhost-lint-dead-find-name-prefix-from
          source
          (str_cat.str-cat "(define " name)
          0)
        body-span))))

(define (selfhost-lint-dead-refs-to-roots-from
  [scan : SelfhostLintDeadScan]
  [refs : lint_svec.Vec]
  [index : i64]) : SelfhostLintDeadScan
  (if (>= index (lint_svec.len (& refs)))
    scan
    (selfhost-lint-dead-refs-to-roots-from
      (selfhost-lint-dead-scan-add-root scan (lint_svec.get (& refs) index ""))
      refs
      (+ index 1))))

(define (selfhost-lint-dead-refs-to-roots
  [scan : SelfhostLintDeadScan]
  [refs : lint_svec.Vec]) : SelfhostLintDeadScan
  (selfhost-lint-dead-refs-to-roots-from scan refs 0))

(define (selfhost-lint-dead-names-refs [names : lint_core.LintNames]) : lint_svec.Vec
  (let
    [refs : lint_svec.Vec (lint_svec.new)]
    (for [index (iterator.range 0 names.len)]
      (set!
        refs
        (selfhost-lint-dead-ref-add
          refs
          (ci.intern-str (array-ref names.ids index)))))
    refs))

(define (selfhost-lint-dead-decl-refs [decl : ast.AstDecl]) : lint_svec.Vec
  (selfhost-lint-dead-names-refs
    (lint_core.lint-decl-names decl (lint_core.lint-names-empty true))))

(define (selfhost-lint-dead-add-node
  [scan : SelfhostLintDeadScan]
  [path : String]
  [module : String]
  [name : String]
  [span : ast.AstSourceSpan]
  [refs : lint_svec.Vec]
  [reportable : bool]) : SelfhostLintDeadScan
  (let
    [node-refs : lint_svec.Vec
      (selfhost-lint-dead-localize-refs
        (owned_view.compiler-owned-shared-view module)
        refs)]
    [key : String
      (selfhost-lint-dead-module-key
        module
        (owned_view.compiler-owned-shared-view name))]
    (selfhost-lint-dead-scan-add-decl
      scan
      (SelfhostLintDeadDecl path name key span node-refs false reportable))))

(define (selfhost-lint-dead-add-visible-node
  [scan : SelfhostLintDeadScan]
  [path : String]
  [module : String]
  [source : (& source str)]
  [name : String]
  [span : ast.AstSourceSpan]
  [refs : lint_svec.Vec]
  [root : bool]
  [reportable : bool]) : SelfhostLintDeadScan
  (let
    [with-node : SelfhostLintDeadScan
      (selfhost-lint-dead-add-node
        scan
        (owned_view.compiler-owned-shared-view path)
        module
        (owned_view.compiler-owned-shared-view name)
        span
        refs
        reportable)]
    [explicit-root : bool
      (and
        (not with-node.forbid)
        (selfhost-lint-suppressed?
          source
          (lint_core.lint-dead-code-finding
            (owned_view.compiler-owned-shared-view name)
            span)))]
    (if root
      (selfhost-lint-dead-scan-add-root with-node name)
      (if explicit-root
        (selfhost-lint-dead-scan-add-root
          with-node
          (selfhost-lint-dead-source-root path name))
        with-node))))

(define (selfhost-lint-dead-scan-decl
  [scan : SelfhostLintDeadScan]
  [path : String]
  [module : String]
  [source : (& source str)]
  [decl : ast.AstDecl]
  [visible-root : bool]
  [requested-report : bool]) : SelfhostLintDeadScan
  (let
    [allow-report : bool
      (and requested-report (not (ast.ast-decl-comptime-only? decl)))]
    [result : SelfhostLintDeadScan
      (match (owned_view.compiler-owned-shared-view decl)
        [(ModuleBody name body-box)
          (selfhost-lint-dead-scan-decls
            scan
            path
            (ci.intern-str name)
            source
            visible-root
            allow-report
            (deref body-box))]
        [(or (Module _) (IncludeStr _ _) (IncludeStrComptime _ _)
             (IncludeStrLzss _ _) (IncludeBin _ _))
          scan]
        [(or (Def _ name _ body) (DefFn _ name _ _ body _))
          (let
            [text : String (ci.intern-str name)]
            [span : ast.AstSourceSpan
              (selfhost-lint-dead-decl-span
                source
                (owned_view.compiler-owned-shared-view text)
                (selfhost-lint-dead-expr-span body))]
            (selfhost-lint-dead-add-visible-node
              scan
              path
              module
              source
              text
              span
              (selfhost-lint-dead-decl-refs
                (owned_view.compiler-owned-shared-view decl))
              visible-root
              allow-report))]
        [(DefMacro _ name _ _ body)
          (selfhost-lint-dead-add-visible-node
            scan
            path
            module
            source
            (ci.intern-str name)
            (selfhost-lint-dead-expr-span body)
            (selfhost-lint-dead-decl-refs
              (owned_view.compiler-owned-shared-view decl))
            visible-root
            allow-report)]
        [(or (Extern _ name _ _ _) (DefEnum _ name _ _)
             (DefEnumLifetimes _ name _ _ _) (DefStruct _ name _ _ _)
             (DefStructLifetimes _ name _ _ _ _) (DefDispatch _ name _))
          (selfhost-lint-dead-add-no-span-node
            scan
            path
            module
            source
            (owned_view.compiler-owned-shared-view decl)
            name
            visible-root
            allow-report)]
        ;; Macro imports and tests reference their names from outside any
        ;; declaration; other imports reference none.
        [(or (Import _ _) (Test _ _ _ _))
          (selfhost-lint-dead-refs-to-roots
            scan
            (selfhost-lint-dead-decl-refs
              (owned_view.compiler-owned-shared-view decl)))]
        [(Unsafe inner)
          (selfhost-lint-dead-scan-decl
            scan
            path
            module
            source
            (deref inner)
            visible-root
            allow-report)])]
    (selfhost-lint-dead-refs-to-roots
      result
      (selfhost-lint-dead-names-refs
        (lint_core.lint-generated-meta-names
          (ast.ast-decl-generated-meta decl)
          (lint_core.lint-names-empty true))))))

;; An extern, type or dispatch declaration: a node without a source span.
(define (selfhost-lint-dead-add-no-span-node
  [scan : SelfhostLintDeadScan]
  [path : String]
  [module : String]
  [source : (& source str)]
  [decl : ast.AstDecl]
  [name : i64]
  [visible-root : bool]
  [reportable : bool]) : SelfhostLintDeadScan
  (selfhost-lint-dead-add-visible-node
    scan
    path
    module
    source
    (ci.intern-str name)
    (lint_core.lint-no-span)
    (selfhost-lint-dead-decl-refs decl)
    visible-root
    reportable))

(define (selfhost-lint-dead-scan-decls
  [scan : SelfhostLintDeadScan]
  [path : String]
  [module : String]
  [source : (& source str)]
  [visible-root : bool]
  [reportable : bool]
  [decls : ast.AstDeclList]) : SelfhostLintDeadScan
  (match (ast.ast-decl-list-step decls)
    [(Nil) scan]
    [(Cons decl rest)
      (match (owned_view.compiler-owned-shared-view decl)
        [(Module name)
          (selfhost-lint-dead-scan-decls
            scan
            path
            (ci.intern-str name)
            source
            visible-root
            reportable
            rest)]
        [(ModuleBody name body-box)
          (selfhost-lint-dead-scan-decls
            (selfhost-lint-dead-scan-decls
              scan
              (owned_view.compiler-owned-shared-view path)
              (ci.intern-str name)
              source
              visible-root
              reportable
              (ast.ast-decl-list-box-shared-view body-box))
            path
            module
            source
            visible-root
            reportable
            rest)]
        [_
          (selfhost-lint-dead-scan-decls
            (selfhost-lint-dead-scan-decl
              scan
              (owned_view.compiler-owned-shared-view path)
              (owned_view.compiler-owned-shared-view module)
              source
              decl
              visible-root
              reportable)
            path
            module
            source
            visible-root
            reportable
            rest)])]))

(define (selfhost-lint-dead-import-aliases-from-decls
  [decls : ast.AstDeclList]
  [aliases : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (match (ast.ast-decl-list-step decls)
    [(Nil) aliases]
    [(Cons decl rest)
      (match decl
        [(Import _ (Spec (Module) _ (Some target) (Some alias) _))
          (selfhost-lint-dead-import-aliases-from-decls
            rest
            (sym_i64_env.sym-i64-bind-id
              aliases
              alias
              (parser.parse-ast-dotted-import-default-alias-id target)))]
        [(ModuleBody _ body-box)
          (selfhost-lint-dead-import-aliases-from-decls
            rest
            (selfhost-lint-dead-import-aliases-from-decls
              (deref body-box)
              aliases))]
        [_ (selfhost-lint-dead-import-aliases-from-decls rest aliases)])]))

(define (selfhost-lint-dead-scan-source-with-cfgs
  [scan : SelfhostLintDeadScan]
  [path : String]
  [source : String]
  [visible-root : bool]
  [reportable : bool]
  [cfgs : sym_i64_env.SymI64Env]) : SelfhostLintDeadScan
  (match (parser.parse-ast-source-diagnostic-with-cfg
    (owned_view.compiler-owned-shared-view path)
    (& source)
    cfgs)
    [(Ok program)
      (match program
        [(Program decls-box)
          (let
            [decls : ast.AstDeclList
              (ast.ast-decl-list-box-shared-view decls-box)]
            (set!
              selfhost-lint-dead-import-aliases
              (selfhost-lint-dead-import-aliases-from-decls
                (owned_view.compiler-owned-shared-view decls)
                (sym_i64_env.sym-i64-empty)))
            (selfhost-lint-dead-scan-decls
              scan
              (owned_view.compiler-owned-shared-view path)
              (selfhost-lint-dead-default-module-from-path path)
              source
              visible-root
              reportable
              decls))])]
    [(Err _) scan]))

(define (selfhost-lint-dead-scan-source
  [scan : SelfhostLintDeadScan]
  [path : String]
  [source : String]
  [visible-root : bool]
  [reportable : bool]
  [invocation : (& SelfhostLintInvocation)]) : SelfhostLintDeadScan
  ;; Branch-union cfgs preserve both supported sides of an expression in one
  ;; AST, so large compiler sources are parsed once while reachability still
  ;; observes summary and detailed compile-profile references.
  (selfhost-lint-dead-scan-source-with-cfgs
    scan
    path
    source
    visible-root
    reportable
    (selfhost-lint-package-dead-cfgs invocation)))

(define (selfhost-lint-dead-scan-append-owned-decls-from
  [scan : SelfhostLintDeadScan]
  [source-scan : SelfhostLintDeadScan]
  [index : i64]) : SelfhostLintDeadScan
  (if (>= index (selfhost-lint-dead-decls-count source-scan.decls))
    scan
    (let
      [decl : SelfhostLintDeadDecl
        (selfhost-lint-dead-decls-ref source-scan.decls index)]
      (selfhost-lint-dead-scan-append-owned-decls-from
        (selfhost-lint-dead-scan-add-decl scan decl)
        source-scan
        (+ index 1)))))

(define (selfhost-lint-dead-scan-append-owned
  [scan : SelfhostLintDeadScan]
  [source-scan : SelfhostLintDeadScan]) : SelfhostLintDeadScan
  ;; with-scratch already cloned source-scan into the enclosing owner. Append
  ;; those now-home-owned values directly so the growing package scan is never
  ;; deep-cloned again for each input file.
  (selfhost-lint-dead-scan-add-roots
    (selfhost-lint-dead-scan-append-owned-decls-from
      scan
      (owned_view.compiler-owned-shared-view source-scan)
      0)
    source-scan.roots))

(defenum ResultSelfhostLintDeadScan
  (Ok SelfhostLintDeadScan)
  (Err (Box cdiag.CompilerDiagnostic)))

(define (clone-result-selfhost-lint-dead-scan
  [value : (& ResultSelfhostLintDeadScan)]) : ResultSelfhostLintDeadScan
  (match value
    [(Ok scan) (Ok (clone-selfhost-lint-dead-scan scan))]
    [(Err diag) (Err (box (cdiag.clone-compiler-diagnostic (& (deref diag)))))]))

(defenum ResultSelfhostLintDeadDecls
  (Ok SelfhostLintDeadDecls)
  (Err (Box cdiag.CompilerDiagnostic)))

(define (selfhost-lint-dead-scan-file-in-scratch
  [scan : SelfhostLintDeadScan]
  [path : String]
  [visible-root : bool]
  [reportable : bool]
  [invocation : (& SelfhostLintInvocation)]) : ResultSelfhostLintDeadScan
  (let
    ;; Package lint needs only compact declaration metadata after scanning a
    ;; file. Clone that metadata home, then release the file's complete AST.
    [home : arena.Arena (arena.current)]
    [pool-arena : i64 (arena.tl_arena_make)]
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities-in-arena
        selfhost-lint-expr-pool-initial-capacity
        selfhost-lint-type-pool-initial-capacity
        pool-arena)]
    [_install-pools : unit
      (unsafe
        (ast.ast-node-pool-compat-context-use! pools))]
    [source-scan : ResultSelfhostLintDeadScan
      (with-scratch
        (let
          [scratch-scan : ResultSelfhostLintDeadScan
            (match (selfhost-lint-read-source (& path))
              [(Err diag) (Err diag)]
              [(Ok source)
                (Ok
                  (unsafe
                    ;; unsafe: installs global AST pool state; replaced before this arena ends
                    (selfhost-lint-dead-scan-source
                      (SelfhostLintDeadScan
                        (selfhost-lint-forbidden?
                          (& invocation.policy)
                          "dead-code")
                        (selfhost-lint-dead-decls-empty)
                        (lint_svec.new))
                      (owned_view.compiler-owned-shared-view path)
                      source
                      visible-root
                      reportable
                      invocation)))])]
          ;; Clear compiler globals while the scratch allocations they may
          ;; reference are still mapped. Allocate any replacement state in
          ;; the enclosing owner, then clone only this file's compact scan
          ;; out before reclaiming its complete AST.
          (in-arena
            home
            (unsafe
              ;; unsafe: resets the global lint caches; they keep no allocation of this arena
              (selfhost-lint-reset-file-state!)))
          scratch-scan))]
    (ast.ast-node-pool-context-reset-to! pools 0 0)
    (ast.ast-node-pool-compat-context-clear!)
    (ast.ast-node-pool-context-destroy-storage! pools)
    (unsafe
      (arena.set! home)
      (arena.tl_arena_destroy (ast.ast-node-pool-context-base-arena pools)))
    (match source-scan
      [(Ok scanned) (Ok (selfhost-lint-dead-scan-append-owned scan scanned))]
      [(Err diag) (Err diag)])))

(define (selfhost-lint-package-dead-scan-files
  [sources : lint_svec.Vec]
  [reportable-sources : (& reportable-sources lint_svec.Vec)]
  [stdlib-roots : lint_svec.Vec]
  [index : i64]
  [visible-root : bool]
  [reportable : bool]
  [scan : SelfhostLintDeadScan]
  [invocation : (& SelfhostLintInvocation)]) : ResultSelfhostLintDeadScan
  (if (>= index (lint_svec.len (& sources)))
    (Ok scan)
    (let
      [path : String (lint_svec.get (& sources) index "")]
      (selfhost-lint-package-dead-scan-files
        sources
        reportable-sources
        (owned_view.compiler-owned-shared-view stdlib-roots)
        (+ index 1)
        visible-root
        reportable
        (try
          (selfhost-lint-dead-scan-file-in-scratch
            scan
            (owned_view.compiler-owned-shared-view path)
            visible-root
            (and
              reportable
              (selfhost-lint-package-dead-source-path?
                path
                reportable-sources
                stdlib-roots))
            invocation))
        invocation))))

(define (selfhost-lint-dead-decls-index-of-from
  [items : SelfhostLintDeadDecls]
  [name : String]) : i64
  (for [index (iterator.range 0 (selfhost-lint-dead-decls-count items))]
    (when
      (string.eq
        (__tl-project-field (selfhost-lint-dead-decls-ref items index) name)
        name)
      (return index)))
  (- 0 1))

(define (selfhost-lint-dead-decls-index-of
  [items : SelfhostLintDeadDecls]
  [name : String]) : i64
  (selfhost-lint-dead-decls-index-of-from items name))

(define (selfhost-lint-dead-decls-index-of-key-from
  [items : SelfhostLintDeadDecls]
  [key : String]) : i64
  (for [index (iterator.range 0 (selfhost-lint-dead-decls-count items))]
    (when
      (string.eq
        (__tl-project-field (selfhost-lint-dead-decls-ref items index) key)
        key)
      (return index)))
  (- 0 1))

(define (selfhost-lint-dead-decls-index-of-key
  [items : SelfhostLintDeadDecls]
  [key : String]) : i64
  (selfhost-lint-dead-decls-index-of-key-from items key))

(define (selfhost-lint-dead-mark-refs-from
  [items : SelfhostLintDeadDecls]
  [refs : lint_svec.Vec]
  [index : i64]) : SelfhostLintDeadDecls
  (if (>= index (lint_svec.len (& refs)))
    items
    (selfhost-lint-dead-mark-refs-from
      (selfhost-lint-dead-mark-reachable-ref
        items
        (lint_svec.get (& refs) index ""))
      refs
      (+ index 1))))

(define (selfhost-lint-dead-mark-reachable-index
  [items : SelfhostLintDeadDecls]
  [index : i64]) : SelfhostLintDeadDecls
  (let
    [decl : SelfhostLintDeadDecl (selfhost-lint-dead-decls-ref items index)]
    (if decl.root
      items
      (let
        [marked : SelfhostLintDeadDecl
          (SelfhostLintDeadDecl
            decl.path
            decl.name
            decl.key
            decl.span
            decl.refs
            true
            decl.reportable)]
        [updated : SelfhostLintDeadDecls
          (selfhost-lint-dead-decls-set
            items
            index
            (owned_view.compiler-owned-shared-view marked))]
        (selfhost-lint-dead-mark-refs-from updated marked.refs 0)))))

(define (selfhost-lint-dead-mark-reachable-name
  [items : SelfhostLintDeadDecls]
  [name : String]) : SelfhostLintDeadDecls
  (let
    [index : i64
      (selfhost-lint-dead-decls-index-of
        (owned_view.compiler-owned-shared-view items)
        name)]
    (if (< index 0)
      items
      (selfhost-lint-dead-mark-reachable-index items index))))

(define (selfhost-lint-dead-mark-reachable-ref
  [items : SelfhostLintDeadDecls]
  [ref : String]) : SelfhostLintDeadDecls
  (if (selfhost-lint-dead-qualified-ref? ref)
    (let
      [index : i64
        (selfhost-lint-dead-decls-index-of-key
          (owned_view.compiler-owned-shared-view items)
          (selfhost-lint-dead-qualified-ref-key ref))]
      (if (< index 0)
        (selfhost-lint-dead-mark-reachable-name
          items
          (selfhost-lint-dead-qualified-ref-fallback ref))
        (selfhost-lint-dead-mark-reachable-index items index)))
    (selfhost-lint-dead-mark-reachable-name items ref)))

(define (selfhost-lint-dead-mark-root-name-from
  [items : SelfhostLintDeadDecls]
  [name : String]
  [index : i64]) : SelfhostLintDeadDecls
  (if (>= index (selfhost-lint-dead-decls-count items))
    items
    (let
      [decl : SelfhostLintDeadDecl (selfhost-lint-dead-decls-ref items index)]
      [next : SelfhostLintDeadDecls
        (if (string.eq decl.name name)
          (selfhost-lint-dead-mark-reachable-index items index)
          items)]
      (selfhost-lint-dead-mark-root-name-from next name (+ index 1)))))

(define (selfhost-lint-dead-mark-source-root-from
  [items : SelfhostLintDeadDecls]
  [path : String]
  [name : String]
  [index : i64]) : SelfhostLintDeadDecls
  (if (>= index (selfhost-lint-dead-decls-count items))
    items
    (let
      [decl : SelfhostLintDeadDecl (selfhost-lint-dead-decls-ref items index)]
      [next : SelfhostLintDeadDecls
        (if (and (string.eq decl.path path) (string.eq decl.name name))
          (selfhost-lint-dead-mark-reachable-index items index)
          items)]
      (selfhost-lint-dead-mark-source-root-from next path name (+ index 1)))))

(define (selfhost-lint-dead-mark-root-name
  [items : SelfhostLintDeadDecls]
  [name : String]) : SelfhostLintDeadDecls
  (cond
    [(selfhost-lint-dead-source-root? name)
      (selfhost-lint-dead-mark-source-root-from
        items
        (selfhost-lint-dead-source-root-path name)
        (selfhost-lint-dead-source-root-name name)
        0)]
    [(selfhost-lint-dead-qualified-ref? name)
      (selfhost-lint-dead-mark-reachable-ref items name)]
    [else (selfhost-lint-dead-mark-root-name-from items name 0)]))

(define (selfhost-lint-dead-mark-roots-from
  [items : SelfhostLintDeadDecls]
  [roots : lint_svec.Vec]
  [index : i64]) : SelfhostLintDeadDecls
  (if (>= index (lint_svec.len (& roots)))
    items
    (selfhost-lint-dead-mark-roots-from
      (selfhost-lint-dead-mark-root-name
        items
        (lint_svec.get (& roots) index ""))
      roots
      (+ index 1))))

(define (selfhost-lint-package-dead-visible-root?
  [kind : compiler_load.CompilerPkgKind]) : bool
  (match kind
    [(CompilerPkgKindBin) false]
    [(CompilerPkgKindLib) true]))

(define (selfhost-lint-package-dead-reportable?
  [kind : compiler_load.CompilerPkgKind]) : bool
  (match kind
    [(CompilerPkgKindBin) true]
    [(CompilerPkgKindLib) false]))

(define (selfhost-lint-package-dead-add-kind-roots
  [scan : SelfhostLintDeadScan]
  [kind : compiler_load.CompilerPkgKind]) : SelfhostLintDeadScan
  (match kind
    [(CompilerPkgKindBin) (selfhost-lint-dead-scan-add-root scan "main")]
    [(CompilerPkgKindLib) scan]))

(define (selfhost-lint-package-kind-entry?
  [kind : compiler_load.CompilerPkgKind]) : bool
  (match kind
    [(CompilerPkgKindBin) true]
    [(CompilerPkgKindLib) false]))

(define (selfhost-lint-package-entry-path
  [manifest-dir : String]
  [manifest : compiler_load.CompilerPkgManifest]) : String
  (compiler_load.compiler-load-normalize-path
    (compiler_load.compiler-load-join-root-path manifest-dir manifest.entry)))

;; Package sources commonly live below `src/`, while package test roots under
;; `src/tests/` import them by module name. Make the entry directory available
;; to the per-file lint loader without classifying it as stdlib-owned source.
(define (selfhost-lint-package-import-roots
  [source-set : package_source_core.PackageSourceSet]
  [stdlib-roots : lint_svec.Vec]) : lint_svec.Vec
  (let
    [manifest : compiler_load.CompilerPkgManifest source-set.manifest]
    [manifest-dir : String source-set.manifest-dir]
    [entry-path : String
      (selfhost-lint-package-entry-path
        (owned_view.compiler-owned-shared-view manifest-dir)
        manifest)]
    [entry-dir : String (compiler_load.compiler-load-dirname entry-path)]
    [source-root : String
      (compiler_load.compiler-load-normalize-path
        (if (= (string.string-length entry-dir) 0)
          manifest-dir
          entry-dir))]
    (if (or
      (= (string.string-length source-root) 0)
      (lint_svec.contains?
        (& stdlib-roots)
        (owned_view.compiler-owned-shared-view source-root)))
      stdlib-roots
      (let
        [roots : lint_svec.Vec stdlib-roots]
        (lint_svec.push-ref! (&mut roots) source-root)
        roots))))

(define (selfhost-lint-package-source-list-contains-from
  [sources : (& sources lint_svec.Vec)]
  [path : (& path str)]) : bool
  (for [index (iterator.range 0 (lint_svec.len (& sources)))]
    (when
      (string.eq
        (compiler_load.compiler-load-normalize-path
          (lint_svec.get (& sources) index ""))
        (compiler_load.compiler-load-normalize-path path))
      (return true)))
  false)

(define (selfhost-lint-package-source-list-contains?
  [sources : (& sources lint_svec.Vec)]
  [path : (& path str)]) : bool
  (selfhost-lint-package-source-list-contains-from sources path))

(define (selfhost-lint-package-empty-source-list) : lint_svec.Vec
  (lint_svec.new))

(define (selfhost-lint-package-stdlib-source?
  [path : (& path str)]
  [stdlib-roots : lint_svec.Vec]) : bool
  (let
    [normalized : String (compiler_load.compiler-load-normalize-path path)]
    [stdlib-path : String
      (if (compiler_load.compiler-load-stdlib-import? normalized)
        normalized
        (compiler_load.compiler-load-stdlib-owned-path-from-roots
          normalized
          (& stdlib-roots)))]
    (compiler_load.compiler-load-stdlib-import? stdlib-path)))

(define (selfhost-lint-package-dead-source-path?
  [path : (& path str)]
  [sources : (& sources lint_svec.Vec)]
  [stdlib-roots : lint_svec.Vec]) : bool
  (and
    (> (string.string-length path) 0)
    (selfhost-lint-package-source-list-contains? sources path)
    (not (selfhost-lint-package-stdlib-source? path stdlib-roots))))

(define (selfhost-lint-package-dead-graph-source-path?
  [path : String]
  [sources : (& sources lint_svec.Vec)]
  [root-sources : (& root-sources lint_svec.Vec)]
  [stdlib-roots : lint_svec.Vec]) : bool
  (and
    (> (string.string-length path) 0)
    (or
      (selfhost-lint-package-source-list-contains? sources path)
      (selfhost-lint-package-source-list-contains? root-sources path))
    (not (selfhost-lint-package-stdlib-source? path stdlib-roots))))

(define (selfhost-lint-package-dead-graph-source-insert
  [items : lint_svec.Vec]
  [path : String]
  [sources : (& sources lint_svec.Vec)]
  [root-sources : (& root-sources lint_svec.Vec)]
  [stdlib-roots : lint_svec.Vec]) : lint_svec.Vec
  (if (selfhost-lint-package-dead-graph-source-path?
    (owned_view.compiler-owned-shared-view path)
    sources
    root-sources
    stdlib-roots)
    (package_source_core.package-source-vec-insert
      items
      (compiler_load.compiler-load-normalize-path path))
    items))

(define (selfhost-lint-dead-manifest-trim-cr [value : String]) : String
  (let
    [n : i64 (string.string-length value)]
    (if (> n 0)
      (if (= (string.string-ref value (- n 1)) '\r')
        (string.substring value 0 (- n 1))
        value)
      value)))

(define (selfhost-lint-dead-manifest-field [line : (& line str)] [target : i64]) : String
  (let
    [n : i64 (string.string-length line)]
    [field : i64 0]
    [start : i64 0]
    [index : i64 0]
    [found : bool false]
    [value : String ""]
    (while (and (<= index n) (not found))
      (let
        [delimiter : bool
          (if (= index n)
            true
            (= (string.string-ref line index) '|'))]
        (if delimiter
          (if (= field target)
            (begin
              (set!
                value
                (selfhost-lint-dead-manifest-trim-cr
                  (string.substring line start (- index start))))
              (set! found true))
            (begin
              (+= field 1)
              (set! start (+ index 1))
              (+= index 1)))
          (+= index 1))))
    value))

(define (selfhost-lint-dead-manifest-line-end
  [source : (& source str)]
  [start : i64]) : i64
  (let
    [n : i64 (string.string-length source)]
    [index : i64 start]
    [done : bool false]
    (while (not done)
      (if (>= index n)
        (set! done true)
        (if (= (string.string-ref source index) '\n')
          (set! done true)
          (+= index 1))))
    index))

(define (selfhost-lint-dead-manifest-roots-from
  [source : (& source str)]
  [manifest-dir : String]
  [index : i64]
  [case-path : String]
  [roots : lint_svec.Vec]) : lint_svec.Vec
  (let
    [n : i64 (string.string-length source)]
    (if (>= index n)
      roots
      (let
        [line-end : i64 (selfhost-lint-dead-manifest-line-end source index)]
        [line : String (string.substring source index (- line-end index))]
        [kind : String (selfhost-lint-dead-manifest-field line 0)]
        [next-index : i64
          (if (< line-end n)
            (+ line-end 1)
            line-end)]
        (cond
          [(string.eq kind "case")
            (let
              [relative : String (selfhost-lint-dead-manifest-field line 2)]
              [next-path : String
                (if (= (string.string-length relative) 0)
                  ""
                  (compiler_load.compiler-load-normalize-path
                    (compiler_load.compiler-load-join-root-path
                      (owned_view.compiler-owned-shared-view manifest-dir)
                      relative)))]
              (selfhost-lint-dead-manifest-roots-from
                source
                manifest-dir
                next-index
                next-path
                roots))]
          [(string.eq kind "lint-root")
            (let
              [name : String (selfhost-lint-dead-manifest-field line 1)]
              [next-roots : lint_svec.Vec
                (if (or
                  (= (string.string-length case-path) 0)
                  (= (string.string-length name) 0))
                  roots
                  (selfhost-lint-dead-root-add
                    roots
                    (selfhost-lint-dead-source-root case-path name)))]
              (selfhost-lint-dead-manifest-roots-from
                source
                manifest-dir
                next-index
                case-path
                next-roots))]
          [(string.eq kind "end")
            (selfhost-lint-dead-manifest-roots-from
              source
              manifest-dir
              next-index
              ""
              roots)]
          [else
            (selfhost-lint-dead-manifest-roots-from
              source
              manifest-dir
              next-index
              case-path
              roots)])))))

(define (selfhost-lint-dead-manifest-roots
  [source : String]
  [manifest-dir : String]) : lint_svec.Vec
  (selfhost-lint-dead-manifest-roots-from
    source
    manifest-dir
    0
    ""
    (lint_svec.new)))

(define (selfhost-lint-package-dead-compile-manifest-dir-from
  [manifest-dir : (& manifest-dir str)]
  [dir-path : (& dir-path str)]
  [entries : (& entries fs.FsStringVector)]
  [index : i64]
  [roots : lint_svec.Vec]) : lint_svec.Vec
  (if (>= index (fs.string-vector-len entries))
    roots
    (let
      [entry : String (fs.string-vector-get entries index "")]
      [next-roots : lint_svec.Vec
        (if (and
          (string.eq (fs.extension (& entry)) "manifest")
          (not (string.eq entry ".manifest")))
          (let
            [entry-path : String
              (compiler_load.compiler-load-join-root-path
                (string.copy dir-path)
                entry)]
            (match (fs.try-file-kind-no-follow (& entry-path))
              [(OkFsFileKind kind)
                (if (fs.file-kind-regular? kind)
                  (selfhost-lint-dead-manifest-roots-from
                    (cli_option.cli-tool-read-source (& entry-path))
                    (string.copy manifest-dir)
                    0
                    ""
                    roots)
                  roots)]
              [(ErrFsFileKind _) roots]))
          roots)]
      (selfhost-lint-package-dead-compile-manifest-dir-from
        manifest-dir
        dir-path
        entries
        (+ index 1)
        next-roots))))

(define (selfhost-lint-package-dead-compile-manifest-roots
  [source-set : package_source_core.PackageSourceSet]) : lint_svec.Vec
  (let
    [manifest-dir : String source-set.manifest-dir]
    [dir-path : String
      (compiler_load.compiler-load-join-root-path
        (string.copy (& manifest-dir))
        "src/compile_manifest.d")]
    (match (fs.try-read-dir (& dir-path))
      [(OkIoStringVector entries)
        (selfhost-lint-package-dead-compile-manifest-dir-from
          (& manifest-dir)
          (& dir-path)
          (& entries)
          0
          (lint_svec.new))]
      [(ErrIoStringVector _) (lint_svec.new)])))

(define (selfhost-lint-package-dead-repository-test-roots
  [source-set : package_source_core.PackageSourceSet]) : lint_svec.Vec
  (match (package_source_core.package-source-scan-optional-dir
    "lint"
    source-set.manifest-dir
    "src/tests"
    (lint_svec.new))
    [(Ok sources) sources]
    [(Err _) (selfhost-lint-package-empty-source-list)]))

(define (selfhost-lint-package-dead-import-paths-from-decls
  [decls : ast.AstDeclList]
  [importer-scan-decls : (& ast.AstDeclList)]
  [importer-path : String]
  [import-root : String]
  [source-set : package_source_core.PackageSourceSet]
  [root-sources : lint_svec.Vec]
  [stdlib-roots : lint_svec.Vec]
  [pools : ast.AstNodePoolContext]
  [package-imports : bool]
  [items : lint_svec.Vec]
  [invocation : (& SelfhostLintInvocation)]) : ResultSelfhostLintDeadImportList
  (match (ast.ast-decl-list-step decls)
    [(Nil) (Ok items)]
    [(Cons decl rest)
      (match decl
        [(Import decl-meta (Spec kind import-path expected-module alias _))
          (if (compiler_load.compiler-load-macro-import-kind? kind)
            (selfhost-lint-package-dead-import-paths-from-decls
              rest
              importer-scan-decls
              importer-path
              import-root
              source-set
              root-sources
              stdlib-roots
              pools
              package-imports
              items
              invocation)
            (let
              [manifest : compiler_load.CompilerPkgManifest
                (owned_view.compiler-owned-shared-view source-set.manifest)]
              [manifest-dir : String
                (owned_view.compiler-owned-shared-view source-set.manifest-dir)]
              (match (if package-imports
                (compiler_load.compiler-load-resolve-package-import-spec
                  (owned_view.compiler-owned-shared-view importer-path)
                  kind
                  (owned_view.compiler-owned-shared-view import-path)
                  expected-module
                  (& stdlib-roots)
                  (owned_view.compiler-owned-shared-view manifest-dir)
                  (& manifest.deps))
                (compiler_load.compiler-load-resolve-import-spec-with-roots
                  (owned_view.compiler-owned-shared-view importer-path)
                  (owned_view.compiler-owned-shared-view import-root)
                  kind
                  (owned_view.compiler-owned-shared-view import-path)
                  expected-module
                  (& stdlib-roots)))
                [(ManifestError diag) (Err diag)]
                [(Err message)
                  (Err
                    (box
                      (cdiag.compiler-diagnostic-tool
                        (LintAnalysis)
                        (cdiag.compiler-diagnostic-at-start
                          importer-path
                          message))))]
                [(Ok resolved)
                  (let
                    [resolved-id : i64
                      (compiler_load.compiler-load-source-path-id resolved)]
                    [package-externs : bool
                      (and
                        package-imports
                        (compiler_load.compiler-load-package-import-externs?
                          kind
                          (& import-path)
                          expected-module
                          (& manifest.deps)))]
                    [preload-candidate : bool
                      (and
                        (not package-externs)
                        (compiler_load.compiler-load-lazy-import-preload-candidate?
                          (& importer-path)
                          kind
                          alias))]
                    [preload-demand : compiler_load.CompilerLoadLazyAliasDemand
                      (compiler_load.compiler-load-lazy-import-preload-demand
                        preload-candidate
                        alias
                        importer-scan-decls
                        pools)]
                    [preload-summary-needed : bool
                      (and
                        preload-candidate
                        (not
                          (or preload-demand.qualified preload-demand.unknown)))]
                    [_preload-summary : unit
                      (if preload-summary-needed
                        (compiler_load.compiler-load-lazy-import-preload-summary-with-pools
                          (& resolved)
                          resolved-id
                          (& stdlib-roots)
                          expected-module
                          (& manifest-dir)
                          (selfhost-lint-package-dead-cfgs invocation)
                          pools)
                        unit)]
                    [preload-skip : bool
                      (and
                        preload-summary-needed
                        (compiler_load.compiler-load-lazy-import-skip?
                          (& importer-path)
                          kind
                          (& resolved)
                          resolved-id
                          expected-module
                          alias
                          importer-scan-decls
                          pools
                          preload-demand
                          (& stdlib-roots)))]
                    [next : lint_svec.Vec
                      (if (or
                        preload-skip
                        (not
                          (selfhost-lint-package-dead-graph-source-path?
                            (owned_view.compiler-owned-shared-view resolved)
                            source-set.sources
                            root-sources
                            (owned_view.compiler-owned-shared-view stdlib-roots))))
                        items
                        (selfhost-lint-dead-root-add
                          items
                          (compiler_load.compiler-load-normalize-path resolved)))]
                    (selfhost-lint-package-dead-import-paths-from-decls
                      rest
                      importer-scan-decls
                      importer-path
                      import-root
                      source-set
                      root-sources
                      stdlib-roots
                      pools
                      package-imports
                      next
                      invocation))])))]
        [(ModuleBody _ body-box)
          (let
            [nested
              (try
                (selfhost-lint-package-dead-import-paths-from-decls
                  (ast.ast-decl-list-box-shared-view body-box)
                  importer-scan-decls
                  (owned_view.compiler-owned-shared-view importer-path)
                  (owned_view.compiler-owned-shared-view import-root)
                  (owned_view.compiler-owned-shared-view source-set)
                  (owned_view.compiler-owned-shared-view root-sources)
                  (owned_view.compiler-owned-shared-view stdlib-roots)
                  pools
                  package-imports
                  items
                  invocation))]
            (selfhost-lint-package-dead-import-paths-from-decls
              rest
              importer-scan-decls
              importer-path
              import-root
              source-set
              root-sources
              stdlib-roots
              pools
              package-imports
              nested
              invocation))]
        [_
          (selfhost-lint-package-dead-import-paths-from-decls
            rest
            importer-scan-decls
            importer-path
            import-root
            source-set
            root-sources
            stdlib-roots
            pools
            package-imports
            items
            invocation)])]))

(define (selfhost-lint-package-dead-file-imports-in-scratch
  [path : String]
  [import-root : String]
  [source-set : package_source_core.PackageSourceSet]
  [root-sources : lint_svec.Vec]
  [stdlib-roots : lint_svec.Vec]
  [package-imports : bool]
  [invocation : (& SelfhostLintInvocation)]) : ResultSelfhostLintDeadImportList
  (let
    ;; Discover the closure one file at a time. Loading every root's complete
    ;; graph here retains duplicate ASTs and makes repository lint unbounded.
    [_reset-file-state : unit (selfhost-lint-reset-file-state!)]
    [home : arena.Arena (arena.current)]
    [pool-arena : i64 (arena.tl_arena_make)]
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities-in-arena
        selfhost-lint-expr-pool-initial-capacity
        selfhost-lint-type-pool-initial-capacity
        pool-arena)]
    [_install-pools : unit
      (unsafe
        (ast.ast-node-pool-compat-context-use! pools))]
    [result : ResultSelfhostLintDeadImportList
      (with-scratch
        (let
          [scratch-result : ResultSelfhostLintDeadImportList
            (match (selfhost-lint-read-source (& path))
              [(Err diag) (Err diag)]
              [(Ok source)
                (match (unsafe
                  ;; unsafe: installs global AST pool state; replaced before this arena ends
                  ;; unsafe: interned names live in the persistent intern arena, not this one
                  (parser.parse-ast-source-diagnostic-with-cfg
                    (owned_view.compiler-owned-shared-view path)
                    (& source)
                    (selfhost-lint-package-dead-cfgs invocation)))
                  [(Err diag) (Err diag)]
                  [(Ok program)
                    (match program
                      [(Program decls-box)
                        (let
                          [decls : ast.AstDeclList
                            (ast.ast-decl-list-box-shared-view decls-box)]
                          [importer-scan-decls : ast.AstDeclList
                            (compiler_load.compiler-load-importer-scan-decls
                              (& decls))]
                          (unsafe
                            ;; unsafe: interned names live in the persistent intern arena, not this one
                            (selfhost-lint-package-dead-import-paths-from-decls
                              decls
                              (& importer-scan-decls)
                              path
                              import-root
                              source-set
                              root-sources
                              stdlib-roots
                              pools
                              package-imports
                              (lint_svec.new)
                              invocation)))])])])]
          (in-arena
            home
            (unsafe
              ;; unsafe: resets the global lint caches; they keep no allocation of this arena
              (selfhost-lint-reset-file-state!)))
          scratch-result))]
    (ast.ast-node-pool-context-reset-to! pools 0 0)
    (ast.ast-node-pool-compat-context-clear!)
    (ast.ast-node-pool-context-destroy-storage! pools)
    (unsafe
      (arena.set! home)
      (arena.tl_arena_destroy (ast.ast-node-pool-context-base-arena pools)))
    result))

(define (selfhost-lint-package-dead-path-closure-from
  [queue : lint_svec.Vec]
  [index : i64]
  [import-root : String]
  [source-set : package_source_core.PackageSourceSet]
  [root-sources : lint_svec.Vec]
  [stdlib-roots : lint_svec.Vec]
  [package-imports : bool]
  [invocation : (& SelfhostLintInvocation)]) : ResultSelfhostLintDeadSourceList
  (if (>= index (lint_svec.len (& queue)))
    (Ok queue)
    (let
      [imports
        (try
          (selfhost-lint-package-dead-file-imports-in-scratch
            (lint_svec.get (& queue) index "")
            (owned_view.compiler-owned-shared-view import-root)
            (owned_view.compiler-owned-shared-view source-set)
            (owned_view.compiler-owned-shared-view root-sources)
            (owned_view.compiler-owned-shared-view stdlib-roots)
            package-imports
            invocation))]
      [next : lint_svec.Vec queue]
      [_append : unit
        (begin
          (for [import-index (iterator.range 0 (lint_svec.len (& imports)))]
            (selfhost-lint-dead-root-add!
              (&mut next)
              (lint_svec.get (& imports) import-index "")))
          unit)]
      (selfhost-lint-package-dead-path-closure-from
        next
        (+ index 1)
        import-root
        source-set
        root-sources
        stdlib-roots
        package-imports
        invocation))))

(define (selfhost-lint-package-dead-merge-paths-from
  [items : lint_svec.Vec]
  [paths : lint_svec.Vec]
  [index : i64]) : lint_svec.Vec
  (if (>= index (lint_svec.len (& paths)))
    items
    (selfhost-lint-package-dead-merge-paths-from
      (package_source_core.package-source-vec-insert
        items
        (lint_svec.get (& paths) index ""))
      paths
      (+ index 1))))

(define (selfhost-lint-package-dead-closure-sources-mode
  [entry-path : String]
  [source-set : package_source_core.PackageSourceSet]
  [root-sources : lint_svec.Vec]
  [stdlib-roots : lint_svec.Vec]
  [items : lint_svec.Vec]
  [package-imports : bool]
  [invocation : (& SelfhostLintInvocation)]) : ResultSelfhostLintDeadSourceList
  (let
    [start : lint_svec.Vec
      (selfhost-lint-package-dead-graph-source-insert
        (lint_svec.new)
        (owned_view.compiler-owned-shared-view entry-path)
        source-set.sources
        root-sources
        (owned_view.compiler-owned-shared-view stdlib-roots))]
    [import-root : String (compiler_load.compiler-load-dirname entry-path)]
    [paths
      (try
        (selfhost-lint-package-dead-path-closure-from
          start
          0
          import-root
          source-set
          root-sources
          stdlib-roots
          package-imports
          invocation))]
    (Ok (selfhost-lint-package-dead-merge-paths-from items paths 0))))

(define (selfhost-lint-package-dead-closure-sources
  [entry-path : String]
  [source-set : package_source_core.PackageSourceSet]
  [root-sources : lint_svec.Vec]
  [stdlib-roots : lint_svec.Vec]
  [items : lint_svec.Vec]
  [invocation : (& SelfhostLintInvocation)]) : ResultSelfhostLintDeadSourceList
  (selfhost-lint-package-dead-closure-sources-mode
    entry-path
    source-set
    root-sources
    stdlib-roots
    items
    true
    invocation))

(define (selfhost-lint-package-dead-root-file-closure-sources
  [entry-path : String]
  [source-set : package_source_core.PackageSourceSet]
  [root-sources : lint_svec.Vec]
  [stdlib-roots : lint_svec.Vec]
  [items : lint_svec.Vec]
  [invocation : (& SelfhostLintInvocation)]) : ResultSelfhostLintDeadSourceList
  (selfhost-lint-package-dead-closure-sources-mode
    entry-path
    source-set
    root-sources
    stdlib-roots
    items
    false
    invocation))

(define (selfhost-lint-package-dead-root-closure-sources-from
  [root-sources : lint_svec.Vec]
  [source-set : package_source_core.PackageSourceSet]
  [stdlib-roots : lint_svec.Vec]
  [items : lint_svec.Vec]
  [index : i64]
  [invocation : (& SelfhostLintInvocation)]) : ResultSelfhostLintDeadSourceList
  (if (>= index (lint_svec.len (& root-sources)))
    (Ok items)
    (let
      [next-sources
        (try
          (selfhost-lint-package-dead-root-file-closure-sources
            (lint_svec.get (& root-sources) index "")
            (owned_view.compiler-owned-shared-view source-set)
            (owned_view.compiler-owned-shared-view root-sources)
            (owned_view.compiler-owned-shared-view stdlib-roots)
            items
            invocation))]
      (selfhost-lint-package-dead-root-closure-sources-from
        root-sources
        source-set
        stdlib-roots
        next-sources
        (+ index 1)
        invocation))))

(define (selfhost-lint-package-dead-root-closure-sources
  [root-sources : lint_svec.Vec]
  [source-set : package_source_core.PackageSourceSet]
  [stdlib-roots : lint_svec.Vec]
  [items : lint_svec.Vec]
  [invocation : (& SelfhostLintInvocation)]) : ResultSelfhostLintDeadSourceList
  (selfhost-lint-package-dead-root-closure-sources-from
    root-sources
    source-set
    stdlib-roots
    items
    0
    invocation))

(define (selfhost-lint-package-dead-sources
  [source-set : package_source_core.PackageSourceSet]
  [stdlib-roots : lint_svec.Vec]
  [invocation : (& SelfhostLintInvocation)]) : ResultSelfhostLintDeadSources
  (let
    [manifest : compiler_load.CompilerPkgManifest source-set.manifest]
    [package-roots : lint_svec.Vec
      (selfhost-lint-package-import-roots
        (owned_view.compiler-owned-shared-view source-set)
        stdlib-roots)]
    [explicit-roots : lint_svec.Vec
      (selfhost-lint-package-dead-compile-manifest-roots
        (owned_view.compiler-owned-shared-view source-set))]
    [kind : compiler_load.CompilerPkgKind manifest.kind]
    (if (selfhost-lint-package-kind-entry? kind)
      (let
        [manifest-dir : String source-set.manifest-dir]
        [entry-path : String
          (selfhost-lint-package-entry-path manifest-dir manifest)]
        [root-sources : lint_svec.Vec
          (selfhost-lint-package-dead-repository-test-roots
            (owned_view.compiler-owned-shared-view source-set))]
        [entry-sources
          (try
            (selfhost-lint-package-dead-closure-sources
              entry-path
              (owned_view.compiler-owned-shared-view source-set)
              (owned_view.compiler-owned-shared-view root-sources)
              (owned_view.compiler-owned-shared-view package-roots)
              (lint_svec.new)
              invocation))]
        [graph-sources
          (try
            (selfhost-lint-package-dead-root-closure-sources
              (owned_view.compiler-owned-shared-view root-sources)
              (owned_view.compiler-owned-shared-view source-set)
              package-roots
              entry-sources
              invocation))]
        (Ok
          (SelfhostLintDeadSourceSet
            graph-sources
            root-sources
            source-set.sources
            explicit-roots)))
      (Ok
        (SelfhostLintDeadSourceSet
          (owned_view.compiler-owned-shared-view source-set.sources)
          (selfhost-lint-package-empty-source-list)
          source-set.sources
          explicit-roots)))))

(define (selfhost-lint-package-dead-code
  [source-set : SelfhostLintDeadSourceSet]
  [stdlib-roots : lint_svec.Vec]
  [kind : compiler_load.CompilerPkgKind]
  [invocation : (& SelfhostLintInvocation)]) : ResultSelfhostLintDeadDecls
  (let
    [visible-root : bool (selfhost-lint-package-dead-visible-root? kind)]
    [reportable : bool (selfhost-lint-package-dead-reportable? kind)]
    [scan : SelfhostLintDeadScan
      (selfhost-lint-dead-scan-add-roots
        (selfhost-lint-package-dead-add-kind-roots
          (try
            (selfhost-lint-package-dead-scan-files
              source-set.sources
              source-set.reportable-sources
              stdlib-roots
              0
              visible-root
              reportable
              (SelfhostLintDeadScan
                (selfhost-lint-forbidden? (& invocation.policy) "dead-code")
                (selfhost-lint-dead-decls-empty)
                (lint_svec.new))
              invocation))
          kind)
        source-set.explicit-roots)]
    (Ok (selfhost-lint-dead-mark-roots-from scan.decls scan.roots 0))))

(define (selfhost-lint-package-dead-finding-active?
  [forbid : bool]
  [source : (& source str)]
  [decl : (& SelfhostLintDeadDecl)]) : bool
  (if (not decl.reportable)
    false
    (if decl.root
      false
      (or
        forbid
        (not
          (selfhost-lint-suppressed?
            source
            (lint_core.lint-dead-code-finding
              (string.copy (& decl.name))
              (ast.AstSourceSpan
                decl.span.start-line
                decl.span.start-col
                decl.span.end-line
                decl.span.end-col))))))))

(define (selfhost-lint-package-dead-print-for-source
  [path : String]
  [source : String]
  [items : SelfhostLintDeadDecls]
  [invocation : (& SelfhostLintInvocation)]
  [files : (&mut (__tl_dyn-array baseline.File))]) : i64
  (let
    [indexed (cdiag.compiler-diagnostic-source-index source)]
    [dead (lint_core.lint-findings-empty)]
    [forbid (selfhost-lint-forbidden? (& invocation.policy) "dead-code")]
    [printed : i64 0]
    (for [index (iterator.range 0 items.len)]
      (let
        [decl (selfhost-lint-dead-decls-ref items index)]
        (when
          (and
            (string.eq (& decl.path) (& path))
            (selfhost-lint-package-dead-finding-active?
              forbid
              (& indexed.text)
              (& decl)))
          (let
            [finding (lint_core.lint-dead-code-finding decl.name decl.span)]
            (when
              (!= invocation.baseline 0)
              (set!
                dead
                (lint_core.lint-findings-add
                  (lint_core.clone-lint-finding (& finding))
                  dead)))
            (selfhost-lint-report-finding
              (string.copy (& path))
              (& indexed)
              finding
              invocation)
            (+= printed 1)))))
    (when
      (!= invocation.baseline 0)
      (baseline.collect-findings!
        invocation.baseline
        (&mut (array-ref files 0))
        (& dead)
        (& invocation.policy.decisions)))
    printed))

;; Lint a file on disk: print its findings + a summary; return 0 (warn-only), or
;; 1 when the file could not be loaded.
;; Exit code for the file driver after a successful lint: `--check` enforcing
;; mode exits 1 when any finding remains; warn-only mode (the default) and a
;; clean file both exit 0. Parse/load failures exit 1 independently of this.
(define (selfhost-lint-enforce-exit [enforcing : bool] [finding-count : i64]) : i64
  (if (and enforcing (> finding-count 0))
    1
    0))

(define (selfhost-lint-reset-file-state!) : unit
  (set! selfhost-lint-typed-error "")
  (lint_core.lint-unused-unsafe-classifier-reset!)
  (tc.tc-prefix-snapshot-cache-clear!)
  (compiler_check_core.compiler-check-reset-pools!)
  (compiler_check_core.compiler-check-reset-interns!)
  (tc.compiler-typecheck-reset-file-state!))

(define selfhost-lint-expr-pool-initial-capacity : i64
  1)
(define selfhost-lint-type-pool-initial-capacity : i64
  1)

(define (selfhost-lint-run-file-in-scratch
  [input-path : String]
  [stdlib-roots : lint_svec.Vec]
  [enforcing : bool]
  [invocation : (& SelfhostLintInvocation)]) : i64
  (let
    ;; Keep each input file's parse/typecheck work in a destroyable arena so a
    ;; long lint batch does not retain earlier files until process exit.
    [home : arena.Arena (arena.current)]
    [pool-arena : i64 (arena.tl_arena_make)]
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities-in-arena
        selfhost-lint-expr-pool-initial-capacity
        selfhost-lint-type-pool-initial-capacity
        pool-arena)]
    [_install-pools : unit
      (unsafe
        (ast.ast-node-pool-compat-context-use! pools))]
    [status : i64
      (with-scratch
        (let
          [file-status : i64
            (unsafe
              ;; unsafe: global lint findings are reset before this arena ends
              (selfhost-lint-file input-path stdlib-roots enforcing invocation))]
          ;; Without an explicit batch reset, the unsafe-surface cache was
          ;; ensured into this file scratch. Release it before with-scratch
          ;; reclaims the arena, and rebuild global state in the enclosing
          ;; owner while the old scratch-backed nodes are still mapped.
          (if (arena.eq?
            (unsafe
              (arena.from-raw-handle selfhost-lint-unsafe-surface-cache-arena))
            (arena.current))
            (unsafe
              ;; unsafe: releases the global lint cache; it keeps no allocation of this arena
              (selfhost-lint-unsafe-surface-cache-release!))
            unit)
          (in-arena
            home
            (unsafe
              ;; unsafe: resets the global lint caches; they keep no allocation of this arena
              (selfhost-lint-reset-file-state!)))
          file-status))]
    (ast.ast-node-pool-context-reset-to! pools 0 0)
    (ast.ast-node-pool-compat-context-clear!)
    (ast.ast-node-pool-context-destroy-storage! pools)
    (unsafe
      (arena.set! home)
      (arena.tl_arena_destroy (ast.ast-node-pool-context-base-arena pools)))
    status))

(define (selfhost-lint-run-file-with-package-dead-in-scratch
  [input-path : String]
  [stdlib-roots : lint_svec.Vec]
  [context : (& SelfhostLintCheckContext)]
  [enforcing : bool]
  [dead-decls : SelfhostLintDeadDecls]
  [invocation : (& SelfhostLintInvocation)]) : i64
  (let
    [home : arena.Arena (arena.current)]
    [pool-arena : i64 (arena.tl_arena_make)]
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities-in-arena
        selfhost-lint-expr-pool-initial-capacity
        selfhost-lint-type-pool-initial-capacity
        pool-arena)]
    [_install-pools : unit
      (unsafe
        (ast.ast-node-pool-compat-context-use! pools))]
    [status : i64
      (with-scratch
        (let
          [file-status : i64
            (unsafe
              ;; unsafe: global lint findings are reset before this arena ends
              (selfhost-lint-file-with-package-dead
                input-path
                stdlib-roots
                context
                enforcing
                dead-decls
                invocation))]
          (if (arena.eq?
            (unsafe
              (arena.from-raw-handle selfhost-lint-unsafe-surface-cache-arena))
            (arena.current))
            (unsafe
              ;; unsafe: releases the global lint cache; it keeps no allocation of this arena
              (selfhost-lint-unsafe-surface-cache-release!))
            unit)
          (in-arena
            home
            (unsafe
              ;; unsafe: resets the global lint caches; they keep no allocation of this arena
              (selfhost-lint-reset-file-state!)))
          file-status))]
    (ast.ast-node-pool-context-reset-to! pools 0 0)
    (ast.ast-node-pool-compat-context-clear!)
    (ast.ast-node-pool-context-destroy-storage! pools)
    (unsafe
      (arena.set! home)
      (arena.tl_arena_destroy (ast.ast-node-pool-context-base-arena pools)))
    status))

(define (selfhost-lint-enabled-findings
  [items : lint_core.LintFindings]
  [policy : (& lint_policy.LintPolicyResolution)]) : lint_core.LintFindings
  (let
    [out (lint_core.lint-findings-empty)]
    (for [i (iterator.range 0 items.len)]
      (let
        [finding (lint_core.lint-findings-ref (& items) i)]
        (when
          (lint_policy.lint-policy-rule-enabled? policy (& finding.rule-id))
          (set! out (lint_core.lint-findings-add finding out)))))
    out))

(define (selfhost-lint-denied?
  [items : (& lint_core.LintFindings)]
  [policy : (& lint_policy.LintPolicyResolution)]) : bool
  (for [i (iterator.range 0 items.len)]
    (when
      (>=
        (lint_core.lint-level-rank
          (&
            (lint_policy.lint-policy-rule-level
              (& policy.decisions)
              (& (array-ref items.slots i).rule-id))))
        2)
      (return true)))
  false)

(define (selfhost-lint-file
  [input-path : String]
  [stdlib-roots : lint_svec.Vec]
  [enforcing : bool]
  [invocation : (& SelfhostLintInvocation)]) : i64
  (let
    [source : String
      (match (selfhost-lint-read-source (& input-path))
        [(Ok contents) contents]
        [(Err diag)
          (return (selfhost-lint-report-source-error (& (deref diag))))])]
    ;; Parse directly INTO the installed compat-context pools rather than the
    ;; plain `parse-ast-source-diagnostic`, whose capture-active/install! dance
    ;; is a no-op under an explicit compat context: when the parse grows
    ;; (reallocates) its captured pool the fresh backing array is dropped, so the
    ;; AST lint walk later reads stale/undersized slots via ast-node-get and
    ;; mis-reports live params/imports as unused on large sources. Threading
    ;; the live context keeps ast-node-get pointed at the grown pool.
    (match (parser.parse-ast-source-diagnostic-with-cfg-and-pools
      (owned_view.compiler-owned-shared-view input-path)
      (& source)
      (selfhost-lint-language-cfgs invocation)
      (ast.ast-node-pool-compat-context-current))
      [(Ok program)
        (let
          [files
            (baseline.file-storage
              invocation.baseline
              (& input-path)
              (& source))]
          [file
            (if (= invocation.baseline 0)
              0
              (unsafe
                (cast (ptr->int (__tl_array-data files)) : i64)))]
          [findings : lint_core.LintFindings
            (selfhost-lint-enabled-findings
              (selfhost-lint-program-and-typed-findings-for-baseline
                (owned_view.compiler-owned-shared-view input-path)
                (owned_view.compiler-owned-shared-view source)
                program
                stdlib-roots
                (& (FileContext))
                (selfhost-lint-language-cfgs invocation)
                (& invocation.policy)
                file)
              (& invocation.policy))]
          [deny
            (and
              (= invocation.baseline 0)
              (selfhost-lint-denied? (& findings) (& invocation.policy)))]
          (when
            (!= file 0)
            (baseline.collect-findings!
              invocation.baseline
              (&mut (array-ref files 0))
              (& findings)
              (& invocation.policy.decisions)))
          (if (string.eq selfhost-lint-typed-error "")
            (begin
              (selfhost-lint-print-findings
                input-path
                source
                (owned_view.compiler-owned-shared-view findings)
                invocation)
              (cli_option.cli-tool-write-report
                (str_cat.str-cat
                  "lint: "
                  (string.int->string
                    (lint_core.lint-findings-count
                      (owned_view.compiler-owned-shared-view findings)))
                  " finding(s)\n"))
              (selfhost-lint-enforce-exit
                (or enforcing deny)
                (lint_core.lint-findings-count findings)))
            (begin
              (cdiag.compiler-diagnostic-report-tool-error
                (LintAnalysis)
                (& input-path)
                (str_cat.str-cat-scoped selfhost-lint-typed-error "\n"))
              1)))]
      [(Err diag)
        (if (events.machine?)
          (compiler_driver_core.compiler-driver-emit-diagnostic! (deref diag))
          (io.print-error
            (cdiag.compiler-diagnostic-render-tool-source (deref diag))))
        1])))

(define (selfhost-lint-file-with-package-dead
  [input-path : String]
  [stdlib-roots : lint_svec.Vec]
  [context : (& SelfhostLintCheckContext)]
  [enforcing : bool]
  [dead-decls : SelfhostLintDeadDecls]
  [invocation : (& SelfhostLintInvocation)]) : i64
  (let
    [source : String
      (match (selfhost-lint-read-source (& input-path))
        [(Ok contents) contents]
        [(Err diag)
          (return (selfhost-lint-report-source-error (& (deref diag))))])]
    ;; Parse directly INTO the installed compat-context pools rather than the
    ;; plain `parse-ast-source-diagnostic`, whose capture-active/install! dance
    ;; is a no-op under an explicit compat context: when the parse grows
    ;; (reallocates) its captured pool the fresh backing array is dropped, so the
    ;; AST lint walk later reads stale/undersized slots via ast-node-get and
    ;; mis-reports live params/imports as unused on large sources. Threading
    ;; the live context keeps ast-node-get pointed at the grown pool.
    (match (parser.parse-ast-source-diagnostic-with-cfg-and-pools
      (owned_view.compiler-owned-shared-view input-path)
      (& source)
      (selfhost-lint-language-cfgs invocation)
      (ast.ast-node-pool-compat-context-current))
      [(Ok program)
        (let
          [files
            (baseline.file-storage
              invocation.baseline
              (& input-path)
              (& source))]
          [file
            (if (= invocation.baseline 0)
              0
              (unsafe
                (cast (ptr->int (__tl_array-data files)) : i64)))]
          [findings : lint_core.LintFindings
            (selfhost-lint-enabled-findings
              (selfhost-lint-program-and-typed-findings-for-baseline
                (owned_view.compiler-owned-shared-view input-path)
                (owned_view.compiler-owned-shared-view source)
                program
                stdlib-roots
                context
                (selfhost-lint-language-cfgs invocation)
                (& invocation.policy)
                file)
              (& invocation.policy))]
          [deny
            (and
              (= invocation.baseline 0)
              (selfhost-lint-denied? (& findings) (& invocation.policy)))]
          (when
            (!= file 0)
            (baseline.collect-findings!
              invocation.baseline
              (&mut (array-ref files 0))
              (& findings)
              (& invocation.policy.decisions)))
          (if (string.eq selfhost-lint-typed-error "")
            (let
              [ordinary-count : i64
                (selfhost-lint-print-findings
                  (owned_view.compiler-owned-shared-view input-path)
                  (owned_view.compiler-owned-shared-view source)
                  findings
                  invocation)]
              [dead-count : i64
                (selfhost-lint-package-dead-print-for-source
                  input-path
                  source
                  dead-decls
                  invocation
                  (&mut files))]
              [total-count : i64 (+ ordinary-count dead-count)]
              (cli_option.cli-tool-write-report
                (str_cat.str-cat
                  "lint: "
                  (string.int->string total-count)
                  " finding(s)\n"))
              (selfhost-lint-enforce-exit
                (or
                  enforcing
                  deny
                  (and
                    (= invocation.baseline 0)
                    (> dead-count 0)
                    (>=
                      (lint_core.lint-level-rank
                        (&
                          (lint_policy.lint-policy-rule-level
                            (& invocation.policy.decisions)
                            "dead-code")))
                      2)))
                total-count))
            (begin
              (cdiag.compiler-diagnostic-report-tool-error
                (LintAnalysis)
                (& input-path)
                (str_cat.str-cat-scoped selfhost-lint-typed-error "\n"))
              1)))]
      [(Err diag)
        (if (events.machine?)
          (compiler_driver_core.compiler-driver-emit-diagnostic! (deref diag))
          (io.print-error
            (cdiag.compiler-diagnostic-render-tool-source (deref diag))))
        1])))

(define (selfhost-lint-files-from
  [input-paths : (& input-paths lint_svec.Vec)]
  [stdlib-roots : lint_svec.Vec]
  [enforcing : bool]
  [print-headers : bool]
  [status : i64]
  [invocation : (& SelfhostLintInvocation)]) : i64
  (for [index (iterator.range 0 (lint_svec.len (& input-paths)))]
    (let
      [input-path : String (lint_svec.get (& input-paths) index "")]
      [file-status : i64
        (begin
          (if print-headers
            (cli_option.cli-tool-write-report
              (str_cat.str-cat
                "--- "
                (owned_view.compiler-owned-shared-view input-path)
                "\n"))
            unit)
          (selfhost-lint-run-file-in-scratch
            input-path
            (owned_view.compiler-owned-shared-view stdlib-roots)
            enforcing
            invocation))]
      (set!
        status
        (if (= status 0)
          file-status
          status))))
  status)

(define (selfhost-lint-files
  [input-paths : (& input-paths lint_svec.Vec)]
  [stdlib-roots : lint_svec.Vec]
  [enforcing : bool]
  [print-headers : bool]
  [status : i64]
  [invocation : (& SelfhostLintInvocation)]) : i64
  (selfhost-lint-unsafe-surface-cache-reset!)
  (tli_cli.tli-batch-cache-begin!)
  (let
    [final-status : i64
      (selfhost-lint-files-from
        input-paths
        stdlib-roots
        enforcing
        print-headers
        status
        invocation)]
    (tli_cli.tli-batch-cache-end!)
    final-status))

(define (selfhost-lint-package-files-from
  [input-paths : (& input-paths lint_svec.Vec)]
  [stdlib-roots : lint_svec.Vec]
  [context : (& SelfhostLintCheckContext)]
  [enforcing : bool]
  [dead-decls : SelfhostLintDeadDecls]
  [print-headers : bool]
  [status : i64]
  [invocation : (& SelfhostLintInvocation)]) : i64
  (for [index (iterator.range 0 (lint_svec.len (& input-paths)))]
    (let
      [input-path : String (lint_svec.get (& input-paths) index "")]
      [file-status : i64
        (begin
          (if print-headers
            (cli_option.cli-tool-write-report
              (str_cat.str-cat
                "--- "
                (owned_view.compiler-owned-shared-view input-path)
                "\n"))
            unit)
          (selfhost-lint-run-file-with-package-dead-in-scratch
            input-path
            (owned_view.compiler-owned-shared-view stdlib-roots)
            context
            enforcing
            (owned_view.compiler-owned-shared-view dead-decls)
            invocation))]
      (set!
        status
        (if (= status 0)
          file-status
          status))))
  status)

(define (selfhost-lint-package-files
  [input-paths : (& input-paths lint_svec.Vec)]
  [stdlib-roots : lint_svec.Vec]
  [context : (& SelfhostLintCheckContext)]
  [enforcing : bool]
  [dead-decls : SelfhostLintDeadDecls]
  [print-headers : bool]
  [status : i64]
  [invocation : (& SelfhostLintInvocation)]) : i64
  (selfhost-lint-unsafe-surface-cache-reset!)
  (tli_cli.tli-batch-cache-begin!)
  (let
    [final-status : i64
      (selfhost-lint-package-files-from
        input-paths
        stdlib-roots
        context
        enforcing
        dead-decls
        print-headers
        status
        invocation)]
    (tli_cli.tli-batch-cache-end!)
    final-status))

(defenum LintBaselineStart
  (Ready i64)
  (Failed i64))

(define (selfhost-lint-start-baseline
  [resolved : (& lint_config.ResolvedLintConfig)]
  [options : baseline.Options]
  [cwd : (& str)]
  [root : (& str)]
  [storage : (&mut (__tl_dyn-array baseline.Run))]) : LintBaselineStart
  (when
    (config_cli.config-report-lint-errors false resolved)
    (return
      (Failed
        (if (> resolved.errors.len 0)
          2
          1))))
  (match resolved.baseline.mode
    [(Disabled)
      (when
        (or
          (> options.generated.len 0)
          (not (string.eq (& options.root) ""))
          (not (string.eq (& options.package) "")))
        (return
          (Failed
            (baseline.error-status
              "baseline options require --baseline or --generate-baseline"))))
      (Ready 0)]
    [_
      (match (baseline.prepare options resolved cwd root)
        [(Err reason) (Failed (baseline.error-status (& reason)))]
        [(Ok run)
          (set! (array-ref storage 0) run)
          (Ready
            (unsafe
              (cast (ptr->int (__tl_array-data (deref storage))) : i64)))])]))

(define (selfhost-lint-package
  [manifest-path : String]
  [has-manifest : bool]
  [cli-options : cli_option.CliCompileOptions]
  [flags : lint_config.LintCompatibility]
  [flat-output : bool]
  [baseline-options : baseline.Options]) : i64
  (match (package_source_core.package-source-discover-diagnostic-for
    "lint"
    manifest-path
    has-manifest)
    [(Err failure)
      (build_run_core.source-tool-report-package-source-failure failure true)
      1]
    [(Ok source-set)
      (compiler_load.compiler-command-session-finish
        (compiler_load.compiler-command-session-enter-with-manifests
          (& cli-options.paths)
          (compiler_load.compiler-package-acquire-local-manifests
            (& source-set.manifest-path)
            (& source-set.manifest)))
        (selfhost-lint-package-sources
          source-set
          cli-options
          flags
          flat-output
          baseline-options))]))

(define (selfhost-lint-package-sources
  [source-set : package_source_core.PackageSourceSet]
  [cli-options : cli_option.CliCompileOptions]
  [flags : lint_config.LintCompatibility]
  [flat-output : bool]
  [baseline-options : baseline.Options]) : i64
  (let
    [compiler : compiler_load.ResolvedCompilerConfig
      (compiler_load.compiler-pkg-resolve-root-config
        (& source-set.manifest.settings)
        (& source-set.manifest-dir)
        (& cli-options))]
    [resolved
      (lint_config.resolve-lint-config
        (& source-set.manifest.settings)
        compiler
        (if (string.eq (& baseline-options.package) "")
          (string.copy (& source-set.manifest.name))
          (string.copy (& baseline-options.package)))
        (string.copy (& source-set.manifest-path))
        ""
        (& cli-options.paths.cwd)
        (& cli-options.paths.debug-path-remap)
        true
        (& flags))]
    [storage (__tl_make-array baseline.Run 1)]
    [address
      (match (selfhost-lint-start-baseline
        (& resolved)
        baseline-options
        (& cli-options.paths.cwd)
        (& source-set.manifest-dir)
        (&mut storage))
        [(Ready value) value]
        [(Failed status) (return status)])]
    [options : compiler_load.ResolvedCompilerValues resolved.compiler.values]
    [invocation : SelfhostLintInvocation
      (SelfhostLintInvocation
        (target_cfg.clone-compiler-target-cfg (& options.target))
        (lint_svec.clone-vec (& options.cfgs))
        options.debug
        flat-output
        address
        resolved.policy)]
    (unless
      (build_run_core.source-tool-validate-package-target-cfg
        (& source-set.manifest-path)
        (& options))
      (return 1))
    (match (build_run_core.source-tool-build-package-deps-only!
      (& source-set.manifest-path)
      (target_cfg.clone-compiler-target-cfg (& options.target))
      (& cli-options)
      (& source-set.manifest))
      [(Ok) unit]
      [(Err failure)
        (return
          (build_run_core.source-tool-report-dependency-worker-failure failure))])
    (compiler_load.compiler-load-session-set-package-profile!
      (compiler_load.compiler-load-serial-test-session-state)
      options.profile)
    (let
      [stdlib-roots : lint_svec.Vec resolved.compiler.stdlib-bindings]
      [context : SelfhostLintCheckContext
        (if (>
          (compiler_load.compiler-pkg-dep-list-count
            (& source-set.manifest.deps.ordered))
          0)
          (PackageContext
            (string.copy (& source-set.manifest-dir))
            (compiler_load.clone-compiler-pkg-deps (& source-set.manifest.deps))
            cli-options)
          (FileContext))]
      [sources : lint_svec.Vec
        (owned_view.compiler-owned-shared-view source-set.sources)]
      [manifest : compiler_load.CompilerPkgManifest
        (owned_view.compiler-owned-shared-view source-set.manifest)]
      [package-roots : lint_svec.Vec
        (selfhost-lint-package-import-roots
          (owned_view.compiler-owned-shared-view source-set)
          (owned_view.compiler-owned-shared-view stdlib-roots))]
      [dead-decls : SelfhostLintDeadDecls
        (if (lint_policy.lint-policy-rule-enabled?
          (& invocation.policy)
          "dead-code")
          (match (selfhost-lint-package-dead-sources
            source-set
            stdlib-roots
            (& invocation))
            [(Ok dead-sources)
              (match (selfhost-lint-package-dead-code
                dead-sources
                (owned_view.compiler-owned-shared-view package-roots)
                manifest.kind
                (& invocation))
                [(Ok decls) decls]
                [(Err diag)
                  (return (selfhost-lint-report-source-error (& (deref diag))))])]
            [(Err diag)
              (return (selfhost-lint-report-source-error (& (deref diag))))])
          (selfhost-lint-dead-decls-empty))]
      [status
        (selfhost-lint-package-files
          sources
          package-roots
          (& context)
          resolved.legacy-check
          dead-decls
          (> (lint_svec.len (& sources)) 1)
          0
          (& invocation))]
      (if (= address 0)
        status
        (baseline.finish (&mut (array-ref storage 0)) status)))))

;; Run the `lint` command over arguments starting at `start`. The staged
;; manual-result-propagation inventory summary goes to stderr only when that
;; rule ran.
(define (selfhost-lint-run-from [start : i64] [count : i64]) : i64
  (let
    [status : i64 (selfhost-lint-run-config-from start count)]
    (lint_manual_result.manual-result-finish-summary!)
    status))

(define (selfhost-lint-run-config-from [start : i64] [count : i64]) : i64
  (match (selfhost-lint-config-from start count)
    [(Ok config baseline-options)
      (match config
        [(File input-paths options flags flat-output)
          (let
            [compiler : compiler_load.ResolvedCompilerConfig
              (compiler_load.compiler-resolve-source-config (& options))]
            [resolved
              (lint_config.resolve-lint-config
                (& (compiler_load.compiler-pkg-settings-empty))
                compiler
                (if (string.eq (& baseline-options.package) "")
                  "sources"
                  (string.copy (& baseline-options.package)))
                ""
                (if (= input-paths.len 1)
                  (lint_svec.get (& input-paths) 0 "")
                  "")
                (& options.paths.cwd)
                (& options.paths.debug-path-remap)
                true
                (& flags))]
            [storage (__tl_make-array baseline.Run 1)]
            [address
              (match (selfhost-lint-start-baseline
                (& resolved)
                baseline-options
                (& options.paths.cwd)
                "."
                (&mut storage))
                [(Ready value) value]
                [(Failed status) (return status)])]
            [values : compiler_load.ResolvedCompilerValues
              resolved.compiler.values]
            [invocation : SelfhostLintInvocation
              (SelfhostLintInvocation
                values.target
                values.cfgs
                values.debug
                flat-output
                address
                resolved.policy)]
            (compiler_load.compiler-command-session-finish
              (compiler_load.compiler-command-session-enter (& options.paths))
              (let
                [status
                  (selfhost-lint-files
                    input-paths
                    resolved.compiler.stdlib-bindings
                    resolved.legacy-check
                    (> (lint_svec.len (& input-paths)) 1)
                    0
                    (& invocation))]
                (if (= address 0)
                  status
                  (baseline.finish (&mut (array-ref storage 0)) status)))))]
        [(Package manifest-path has-manifest options flags flat-output)
          (selfhost-lint-package
            manifest-path
            has-manifest
            options
            flags
            flat-output
            baseline-options)])]
    [(Err message)
      (if (events.machine?)
        (events.report-error (& message))
        (cdiag.compiler-diagnostic-report-tool-error
          (ToolUsage)
          ""
          (str_cat.str-cat message "\n")))
      2]))