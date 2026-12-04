(import cli_option_core as cli_option)
(import compiler_load as load)
(import compiler_ir_types as ir)
(import lint_config_schema as schema)
(import lint_policy_core as policy)
(import stdlib.clone)
(import stdlib.fs)
(import stdlib.iterator)
(import stdlib.io)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.vector)
(import (vector.vector schema.SpannedLintDeclaration core) as declarations)

;: Parsed invocation overrides. Relative CLI paths bind to the captured invocation
;: directory. A ratchet-only request applies to the selected manifest binding.
(defenum CliBaselineSelection
  (Inherit)
  (Select schema.BaselineMode String))

(defenum CliRatchet
  (Unspecified)
  (Report)
  (Stale))

(defstruct CliBaseline
  (selection CliBaselineSelection)
  (ratchet CliRatchet))

(defstruct LintCompatibility
  (deprecated-string-concat bool)
  (redundant-function-name bool)
  (redundant-begin bool)
  (manual-result-propagation bool)
  (covered-match-arm bool)
  (name-case bool)
  (noncanonical-boolean-expression bool)
  (identical-if-branches bool)
  (check bool)
  (baseline CliBaseline))

(define (lint-compatibility) : LintCompatibility
  (LintCompatibility
    false
    false
    false
    false
    false
    false
    false
    false
    false
    (CliBaseline Inherit Unspecified)))

(define (compatibility-option!
  [flags : (&mut LintCompatibility)]
  [name : (& str)]) : bool
  (cond
    [(string.eq name "--check") (set! flags.check true)]
    [(string.eq name "--deprecated-string-concat")
      (set! flags.deprecated-string-concat true)]
    [(string.eq name "--redundant-function-name")
      (set! flags.redundant-function-name true)]
    [(string.eq name "--redundant-begin") (set! flags.redundant-begin true)]
    [(string.eq name "--manual-result-propagation")
      (set! flags.manual-result-propagation true)]
    [(string.eq name "--covered-match-arm") (set! flags.covered-match-arm true)]
    [(string.eq name "--name-case") (set! flags.name-case true)]
    [(string.eq name "--noncanonical-boolean-expression")
      (set! flags.noncanonical-boolean-expression true)]
    [(string.eq name "--identical-if-branches")
      (set! flags.identical-if-branches true)]
    [else (return false)])
  true)

(defstruct BaselineBinding
  (mode schema.BaselineMode)
  (logical String)
  (bound-path String)
  (remapped-path String)
  (origin policy.LintPolicyOrigin)
  (mode-origin policy.LintPolicyOrigin))

(defenum ConfigErrorKind
  (DuplicateBaseline)
  (InvalidMode)
  (InvalidRemap)
  (PathConflict)
  (MissingBaseline))

(defstruct ConfigError
  (kind ConfigErrorKind)
  (origin policy.LintPolicyOrigin)
  (message String))

(import (vector.vector ConfigError core) as errors)

(defstruct ResolvedLintConfig
  (compiler load.ResolvedCompilerConfig)
  (package String)
  (manifest String)
  (source String)
  (remap ir.CompilerDebugPathRemap)
  (remap-origin policy.LintPolicyOrigin)
  (policy policy.LintPolicyResolution)
  (baseline BaselineBinding)
  (legacy-check bool)
  (check-origin policy.LintPolicyOrigin)
  (errors errors.Vec))

(define (bind-baseline
  [mode : schema.BaselineMode]
  [logical : (& str)]
  [directory : (& str)]
  [remap : (& ir.CompilerDebugPathRemap)]
  [origin : policy.LintPolicyOrigin]) : BaselineBinding
  (let
    [physical : String
      (if (string.eq logical "")
        ""
        (cli_option.compiler-invocation-path logical directory))]
    (BaselineBinding
      mode
      (string.copy logical)
      (string.copy (& physical))
      (ir.compiler-debug-path-remap remap physical)
      (clone.deep origin)
      origin)))

(define (lint-config-layer!
  [rows : (& declarations.Vec)]
  [layer : policy.LintPolicyLayer]
  [scope : (& str)]
  [selected : bool]
  [cwd : (& str)]
  [remap : (& ir.CompilerDebugPathRemap)]
  [assignments : (&mut policy.LintPolicyAssignments)]
  [baseline : (&mut BaselineBinding)]
  [problems : (&mut errors.Vec)]) : unit
  (let
    [seen-baseline : bool false]
    (for [i (iterator.range 0 (declarations.len rows))]
      (let
        [row : schema.SpannedLintDeclaration
          (schema.clone-spanned-lint-declaration (& (array-ref rows.slots i)))]
        [origin : policy.LintPolicyOrigin
          (policy.LintPolicyOrigin
            (string.copy scope)
            (cli_option.compiler-invocation-path (& row.path) cwd)
            row.span.start-line
            row.span.start-col
            row.span.end-line
            row.span.end-col
            (match (& row.value)
              [(Rule name _) (str_cat.str-cat "rule " (string.copy name))]
              [(Group name _) (str_cat.str-cat "group " (string.copy name))]
              [(Baseline _ _) "baseline"]))]
        (match (& row.value)
          [(Baseline mode spelling)
            (when
              seen-baseline
              (errors.push-ref!
                problems
                (ConfigError
                  DuplicateBaseline
                  (clone.deep origin)
                  "duplicate lint baseline declaration")))
            (set! seen-baseline true)
            (when
              selected
              (set!
                (deref baseline)
                (bind-baseline
                  mode
                  spelling
                  (& (load.compiler-load-dirname (& origin.path)))
                  remap
                  origin)))]
          [(Rule name level)
            (set!
              (array-ref assignments.slots assignments.len)
              (policy.LintPolicyAssignment
                (Rule (string.copy name))
                level
                layer
                Exact
                selected
                origin))
            (+= assignments.len 1)]
          [(Group name level)
            (set!
              (array-ref assignments.slots assignments.len)
              (policy.LintPolicyAssignment
                (Group (string.copy name))
                level
                layer
                Exact
                selected
                origin))
            (+= assignments.len 1)])))))

(define (same-existing-file? [path : (& str)] [manifest : (& str)]) : bool
  (and
    (not (string.eq manifest ""))
    (match (fs.file-identity path)
      [(OkFsFileIdentity target)
        (match (fs.file-identity manifest)
          [(OkFsFileIdentity owner)
            (and (= target.device owner.device) (= target.file owner.file))]
          [_ false])]
      [_ false])))

(define (resolve-lint-config
  [settings : (& load.CompilerPkgSettings)]
  [compiler : load.ResolvedCompilerConfig]
  [package : String]
  [manifest : String]
  [source : String]
  [cwd : (& str)]
  [remap-spec : (& str)]
  [root : bool]
  [flags : (& LintCompatibility)]) : ResolvedLintConfig
  (let
    [cli : policy.LintPolicyAssignments
      (policy.lint-policy-legacy-assignments
        (and root flags.deprecated-string-concat)
        (and root flags.redundant-function-name)
        (and root flags.redundant-begin)
        (and root flags.manual-result-propagation)
        (and root flags.covered-match-arm)
        false
        (and root flags.name-case)
        (and root flags.noncanonical-boolean-expression)
        (and root flags.identical-if-branches))]
    [slots : policy.LintPolicyAssignments
      (policy.LintPolicyAssignments
        (__tl_make-array
          policy.LintPolicyAssignment
          (+
            1
            cli.len
            (declarations.len (& settings.project.lint))
            (declarations.len (& settings.dev.lint))
            (declarations.len (& settings.release.lint))
            (declarations.len (& settings.linux.lint))
            (declarations.len (& settings.windows.lint))))
        0)]
    [remap : ir.CompilerDebugPathRemap
      (ir.compiler-debug-path-remap-parse remap-spec)]
    [baseline : BaselineBinding
      (bind-baseline
        Disabled
        ""
        cwd
        (& remap)
        (policy.lint-policy-origin "builtin" "compiler default"))]
    [problems : errors.Vec (errors.new)]
    [dev : bool
      (match compiler.values.profile
        [(Dev) true]
        [(Release) false])]
    [linux : bool
      (match compiler.values.target
        [(Linux) true]
        [(Windows) false])]
    (unless
      (or (string.eq remap-spec "") (> (string.string-length (& remap.from)) 0))
      (errors.push-ref!
        (&mut problems)
        (ConfigError
          InvalidRemap
          (policy.lint-policy-origin "environment" "TYPELISP_REMAP_PATH_PREFIX")
          "invalid remap prefix, expected FROM=TO")))
    (lint-config-layer!
      (& settings.project.lint)
      Project
      "project"
      true
      cwd
      (& remap)
      (&mut slots)
      (&mut baseline)
      (&mut problems))
    (lint-config-layer!
      (& settings.dev.lint)
      Profile
      "profile dev"
      dev
      cwd
      (& remap)
      (&mut slots)
      (&mut baseline)
      (&mut problems))
    (lint-config-layer!
      (& settings.release.lint)
      Profile
      "profile release"
      (not dev)
      cwd
      (& remap)
      (&mut slots)
      (&mut baseline)
      (&mut problems))
    (lint-config-layer!
      (& settings.linux.lint)
      Target
      "target linux-x86_64"
      linux
      cwd
      (& remap)
      (&mut slots)
      (&mut baseline)
      (&mut problems))
    (lint-config-layer!
      (& settings.windows.lint)
      Target
      "target windows-x86_64"
      (not linux)
      cwd
      (& remap)
      (&mut slots)
      (&mut baseline)
      (&mut problems))
    (for [i (iterator.range 0 cli.len)]
      (set!
        (array-ref slots.slots slots.len)
        (clone.deep (array-ref cli.slots i)))
      (+= slots.len 1))
    (when
      root
      (match (& flags.baseline.selection)
        [(Inherit) unit]
        [(Select mode logical)
          (let
            [origin : policy.LintPolicyOrigin
              (policy.lint-policy-origin
                "cli"
                (match mode
                  [(Generate) "--generate-baseline"]
                  [_ "--baseline"]))]
            (unless
              (=
                (match mode
                  [(Disabled) true]
                  [_ false])
                (string.eq logical ""))
              (errors.push-ref!
                (&mut problems)
                (ConfigError
                  InvalidMode
                  (clone.deep origin)
                  "baseline mode and path disagree")))
            (set! baseline (bind-baseline mode logical cwd (& remap) origin)))])
      (match flags.baseline.ratchet
        [(Unspecified) unit]
        [(or (Report) (Stale))
          (let
            [origin : policy.LintPolicyOrigin
              (policy.lint-policy-origin "cli" "--baseline-ratchet")]
            (match baseline.mode
              [(or (Check) (Ratchet))
                (set!
                  baseline.mode
                  (match flags.baseline.ratchet
                    [(Stale) Ratchet]
                    [_ Check]))
                (set! baseline.mode-origin origin)]
              [_
                (errors.push-ref!
                  (&mut problems)
                  (ConfigError
                    InvalidMode
                    origin
                    "baseline ratchet requires a check baseline"))]))]))
    (when
      (and
        root
        flags.check
        (match baseline.mode
          [(Disabled) false]
          [_ true]))
      (errors.push-ref!
        (&mut problems)
        (ConfigError
          InvalidMode
          (policy.lint-policy-origin "cli" "--check")
          "--check enforces all findings; choose one enforcement mode")))
    (let
      [owner-file : String
        (if (string.eq manifest "")
          ""
          (cli_option.compiler-invocation-path (& manifest) cwd))]
      (unless
        (string.eq baseline.bound-path "")
        (let
          [mapped-manifest : String
            (ir.compiler-debug-path-remap
              (& remap)
              (string.copy (& owner-file)))]
          (when
            (or
              (string.eq baseline.bound-path owner-file)
              (same-existing-file? (& baseline.bound-path) (& owner-file))
              (string.eq baseline.remapped-path mapped-manifest)
              (string.eq baseline.remapped-path ""))
            (errors.push-ref!
              (&mut problems)
              (ConfigError
                PathConflict
                (clone.deep baseline.origin)
                "lint baseline path conflicts with the manifest or its remapped identity")))))
      (when
        (match baseline.mode
          [(Check) true]
          [(Ratchet) true]
          [_ false])
        (unless
          (match (fs.try-file-kind (& baseline.bound-path))
            [(OkFsFileKind kind) (fs.file-kind-regular? kind)]
            [_ false])
          (errors.push-ref!
            (&mut problems)
            (ConfigError
              MissingBaseline
              (clone.deep baseline.origin)
              "configured lint baseline is missing or is not a regular file"))))
      (ResolvedLintConfig
        compiler
        package
        owner-file
        source
        remap
        (if (string.eq remap-spec "")
          (policy.lint-policy-origin "builtin" "compiler default")
          (policy.lint-policy-origin "environment" "TYPELISP_REMAP_PATH_PREFIX"))
        (policy.lint-policy-resolve (policy.lint-policy-groups-empty) slots)
        baseline
        (and root flags.check)
        (if (and root flags.check)
          (policy.lint-policy-origin "cli" "--check")
          (policy.lint-policy-origin "builtin" "compiler default"))
        problems))))

(test
  dependency-excludes-root-cli-policy-and-baseline
  (let
    [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
    [flags : LintCompatibility
      (LintCompatibility
        true
        false
        false
        false
        false
        false
        false
        false
        true
        (CliBaseline (Select Generate "root.jsonl") Unspecified))]
    [settings : load.CompilerPkgSettings (load.compiler-pkg-settings-empty)]
    [dep : ResolvedLintConfig
      (resolve-lint-config
        (& settings)
        (load.compiler-resolve-source-config (& options))
        "dep"
        "/pkg/dep/typelisp.pkg"
        ""
        "/invocation"
        ""
        false
        (& flags))]
    [root : ResolvedLintConfig
      (resolve-lint-config
        (& settings)
        (load.compiler-resolve-source-config (& options))
        "root"
        "/pkg/typelisp.pkg"
        ""
        "/invocation"
        "/invocation=/src"
        true
        (& flags))]
    (unless
      (and
        (= dep.errors.len 0)
        (= dep.policy.assignments.len 0)
        (not dep.legacy-check)
        (string.eq dep.baseline.bound-path "")
        (= root.errors.len 1)
        (match (array-ref root.errors.slots 0).kind
          [(InvalidMode) true]
          [_ false])
        (string.eq (& (array-ref root.errors.slots 0).origin.reason) "--check")
        (= root.policy.assignments.len 1)
        root.legacy-check
        (string.eq root.baseline.bound-path "/invocation/root.jsonl")
        (string.eq root.baseline.remapped-path "/src/root.jsonl"))
      (io.panic
        "artifact lint options lost their root ownership or invocation binding"))))

(test
  baseline-path-and-ratchet-origins
  (let
    [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
    (for [i (iterator.range 0 2)]
      (let
        [flags : LintCompatibility
          (LintCompatibility
            false
            false
            false
            false
            false
            false
            false
            false
            false
            (CliBaseline
              (Select Check "src/lint_config_core.tl")
              (if (= i 0)
                Report
                Stale)))]
        [resolved
          (resolve-lint-config
            (& (load.compiler-pkg-settings-empty))
            (load.compiler-resolve-source-config (& options))
            ""
            ""
            "src/main.tl"
            (& options.paths.cwd)
            ""
            true
            (& flags))]
        (unless
          (and
            (= resolved.errors.len 0)
            (string.eq resolved.baseline.origin.reason "--baseline")
            (string.eq
              resolved.baseline.mode-origin.reason
              "--baseline-ratchet")
            (match resolved.baseline.mode
              [(Check) (= i 0)]
              [(Ratchet) (= i 1)]
              [_ false]))
          (io.panic "explicit baseline and ratchet lost their separate origins"))))))