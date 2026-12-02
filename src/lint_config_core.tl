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
(defenum CliBaseline
  (Inherit)
  (Select schema.BaselineMode String)
  (SetRatchet bool))

(defstruct LintCompatibility
  (deprecated-string-concat bool)
  (redundant-function-name bool)
  (redundant-begin bool)
  (name-case bool)
  (check bool)
  (baseline CliBaseline))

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

(define (resolve-lint-config
  [settings : (& load.CompilerPkgSettings)]
  [compiler : load.ResolvedCompilerConfig]
  [package : String]
  [manifest : String]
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
        false
        (and root flags.name-case))]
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
      (match (& flags.baseline)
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
            (set! baseline (bind-baseline mode logical cwd (& remap) origin)))]
        [(SetRatchet strict)
          (let
            [origin : policy.LintPolicyOrigin
              (policy.lint-policy-origin "cli" "--baseline-ratchet")]
            (match baseline.mode
              [(or (Check) (Ratchet))
                (set!
                  baseline.mode
                  (if strict
                    Ratchet
                    Check))
                (set! baseline.mode-origin origin)]
              [_
                (errors.push-ref!
                  (&mut problems)
                  (ConfigError
                    InvalidMode
                    origin
                    "baseline ratchet requires a check baseline"))]))]))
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
        true
        (Select Generate "root.jsonl"))]
    [settings : load.CompilerPkgSettings (load.compiler-pkg-settings-empty)]
    [dep : ResolvedLintConfig
      (resolve-lint-config
        (& settings)
        (load.compiler-resolve-source-config (& options))
        "dep"
        "/pkg/dep/typelisp.pkg"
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
        (= root.errors.len 0)
        (= root.policy.assignments.len 1)
        root.legacy-check
        (string.eq root.baseline.bound-path "/invocation/root.jsonl")
        (string.eq root.baseline.remapped-path "/src/root.jsonl"))
      (io.panic
        "artifact lint options lost their root ownership or invocation binding"))))