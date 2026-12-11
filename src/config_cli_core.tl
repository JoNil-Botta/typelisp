;; Explain a build using the same manifest, profile and compile option resolver.
(import lint_core)
(import cli_event_core as events)
(import compiler_ast_types as ast)
(import lint_config_core as lint_config)
(import lint_config_schema as lint_schema)
(import lint_baseline_cli as baseline)
(import lint_policy_core as lint_policy)
(import build_run_core as build_run)
(import cli_option_core as cli)
(import compiler_load as load)
(import compiler_diagnostic as diag)
(import compiler_opt_level as opt)
(import compiler_optimize as optimize)
(import compiler_target_cfg_core as target_cfg)
(import native_tool_config_core as native_tools)
(import package_profile_core as pkg_profile)
(import package_policy_core as pkg_policy)
(import tli_cli_core as tli)
(import user_config_core as user_config)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.json)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import (vector.vector json.Json core) as jvec)
(import (vector.vector load.ResolvedCompilerOrigin core) as config_origins)

(define (config-origin-name [origin : (& load.ResolvedCompilerOrigin)]) : String
  (match origin
    [(Builtin) "builtin"]
    [(OptimizationDefault) "derived"]
    [(ManifestProject) "manifest-project"]
    [(ManifestProfile) "manifest-profile"]
    [(ManifestTarget) "manifest-target"]
    [(GraphTarget) "graph-target"]
    [(Environment) "environment"]
    [(Invocation) "cli"]))

;; Normalized URLs use ":/". A Windows drive can also appear inside a
;; diagnostic when it quotes the manifest path supplied to the command.
(define (config-quoted-path-at? [text : (& str)] [quoted : (& str)] [at : i64]) : bool
  (let
    [size : i64 (string.string-length quoted)]
    (when
      (or (= size 0) (< at 0) (> (+ at size) (string.string-length text)))
      (return false))
    ;; Recovery joins package members with the native separator, even
    ;; when the caller supplied a forward-slash path.
    (for [i (iterator.range 0 size)]
      (let
        [a : char (string.string-ref text (+ at i))]
        [b : char (string.string-ref quoted i)]
        (unless
          (or (= a b) (and (fs.path-separator? a) (fs.path-separator? b)))
          (return false))))
    true))

(define (config-contains-url? [value : (& str)] [quoted-path : (& str)]) : bool
  (when (string.contains value "://") (return true))
  (let
    [n : i64 (string.string-length value)]
    [colon : i64 (string.index-of-byte value 0 (cast ':' : u8))]
    (while (and (>= colon 0) (< (+ colon 1) n))
      (when
        (and
          (= (string.string-ref value (+ colon 1)) '/')
          (!= colon 1)
          (not (config-quoted-path-at? value quoted-path (- colon 2))))
        (return true))
      (set! colon (string.index-of-byte value (+ colon 1) (cast ':' : u8))))
    false))

(define (config-redact [value : (& str)] [sensitive : bool]) : String
  (if (or sensitive (config-contains-url? value ""))
    "<redacted>"
    (string.copy value)))

(define (config-manifest-error-detail [message : (& str)] [path : (& str)]) : String
  (let
    ;; Restrict the exception to a quoted path under this manifest's directory.
    ;; Continue scanning the rest of the diagnostic for URL fields.
    [end : i64 (fs.last-separator-index path)]
    [quoted-path : String
      (if (< end 0)
        ""
        (str_cat.str-cat "'" (string.substring path 0 (+ end 1))))]
    (if (config-contains-url? message (& quoted-path))
      "<redacted>"
      (string.copy message))))

(defstruct ConfigOutput
  (structured bool)
  (settings jvec.Vec)
  (shadowed jvec.Vec))

(define (config-emit
  [output : (&mut ConfigOutput)]
  [key : String]
  [value : json.Json]
  [origin : String]
  [reason : String]
  [shadowed : bool]
  [fields : json.JsonMemberSeq]) : unit
  (if output.structured
    (let
      [row : json.Json
        (json.JsonObject
          (box
            (json.member-cons
              "key"
              (json.JsonString key)
              (json.member-cons
                "value"
                value
                (json.member-cons
                  "origin"
                  (json.JsonString origin)
                  (json.member-cons "reason" (json.JsonString reason) fields))))))]
      (if shadowed
        (jvec.push-ref! (&mut output.shadowed) row)
        (jvec.push-ref! (&mut output.settings) row)))
    (io.print-format
      "{}{} = {} [{}] ({})\n"
      (if shadowed
        "  shadowed "
        "")
      key
      (json.stringify value)
      origin
      (json.escape-string (& reason)))))

(define (config-emit-resolved-ref
  [output : (&mut ConfigOutput)]
  [key : String]
  [value : json.Json]
  [origin : (& load.ResolvedCompilerOrigin)]
  [shadowed : bool]) : unit
  (config-emit
    output
    key
    value
    (config-origin-name origin)
    (load.resolved-compiler-origin-reason origin)
    shadowed
    (json.member-list-empty)))

(define (config-emit-resolved
  [output : (&mut ConfigOutput)]
  [key : String]
  [value : json.Json]
  [origin : load.ResolvedCompilerOrigin]
  [shadowed : bool]) : unit
  (config-emit-resolved-ref output key value (& origin) shadowed))

(defmacro (config-emit-when
  [cond-expr : Expr]
  [output : Expr]
  [key : Expr]
  [value : Expr]
  [origin : Expr]
  [shadowed : Expr]) : Expr
  `(when
    ,cond-expr
    (config-emit-resolved ,output ,key ,value ,origin ,shadowed)))

(define (config-text-value [value : (& str)] [redact : bool]) : json.Json
  (json.JsonString (config-redact value redact)))

(define (config-empty-list [output : (&mut ConfigOutput)] [key : String]) : unit
  (config-emit
    output
    key
    (json.JsonArray (box (json.list-empty)))
    "builtin"
    "no configured entries"
    false
    (json.member-list-empty)))

(define (config-emit-list
  [output : (&mut ConfigOutput)]
  [key : (& str)]
  [values : (& svec.Vec)]
  [origins : (& config_origins.Vec)]) : unit
  (when (= (svec.len values) 0) (config-empty-list output (string.copy key)))
  (for [index (iterator.range 0 (svec.len values))]
    (let
      [origin : load.ResolvedCompilerOrigin
        (config_origins.get origins index Builtin)]
      [value : String (svec.get values index "")]
      [redact : bool
        (match origin
          [(Environment) true]
          [_ false])]
      (config-emit-resolved
        output
        (string.copy key)
        (config-text-value (& value) redact)
        origin
        false))))

(define (config-emit-shadowed-list-layer
  [output : (&mut ConfigOutput)]
  [seen : (&mut svec.Vec)]
  [key : (& str)]
  [values : (& svec.Vec)]
  [directory : (& str)]
  [paths : bool]
  [origin : load.ResolvedCompilerOrigin]) : unit
  (for [index (iterator.range 0 (svec.len values))]
    (let
      [raw : String (svec.get values index "")]
      [value : String
        (if (and paths (not (string.eq directory "")))
          (cli.compiler-invocation-path (& raw) directory)
          raw)]
      (if (svec.contains? seen (& value))
        (config-emit-resolved
          output
          (string.copy key)
          (config-text-value (& value) false)
          origin
          true)
        (svec.push-ref! seen value)))))

(define (config-emit-shadowed-list-pair
  [output : (&mut ConfigOutput)]
  [roots : (&mut svec.Vec)]
  [cfgs : (&mut svec.Vec)]
  [root-values : (& svec.Vec)]
  [cfg-values : (& svec.Vec)]
  [directory : (& str)]
  [origin : load.ResolvedCompilerOrigin]) : unit
  (config-emit-shadowed-list-layer
    output
    roots
    "stdlib-root"
    root-values
    directory
    true
    origin)
  (config-emit-shadowed-list-layer output cfgs "cfg" cfg-values "" false origin))

(define (config-emit-shadowed-lists
  [output : (&mut ConfigOutput)]
  [options : (& cli.CliCompileOptions)]
  [resolved : (& resolved load.ResolvedCompilerConfig)]
  [project : (& load.CompilerPkgOverrides)]
  [specific : (& load.CompilerPkgOverrides)]) : unit
  (let
    [roots : svec.Vec (svec.new)]
    [cfgs : svec.Vec (svec.new)]
    [directory : (& resolved str) (& resolved.origins.manifest-directory)]
    (config-emit-shadowed-list-pair
      output
      (&mut roots)
      (&mut cfgs)
      (& options.stdlib-roots)
      (& options.cfgs)
      (& options.paths.cwd)
      Invocation)
    (config-emit-shadowed-list-pair
      output
      (&mut roots)
      (&mut cfgs)
      (& specific.stdlib-roots)
      (& specific.cfgs)
      directory
      ManifestTarget)
    (config-emit-shadowed-list-pair
      output
      (&mut roots)
      (&mut cfgs)
      (& project.stdlib-roots)
      (& project.cfgs)
      directory
      ManifestProject)
    (config-emit-when
      (and
        (not (string.eq (& options.paths.stdlib-fallback) ""))
        (svec.contains? (& roots) (& options.paths.stdlib-fallback)))
      output
      "stdlib-root"
      (json.JsonString "<redacted>")
      Environment
      true)))

(define (config-opt-value [value : i64]) : json.Json
  (if (opt.opt-level-size? value)
    (json.JsonString "s")
    (json.i64->number value)))

(define (config-target-value [target : (& target_cfg.CompilerTargetCfg)]) : json.Json
  (json.JsonString
    (cli.cli-option-target-name (target_cfg.clone-compiler-target-cfg target))))

(define (config-backend-mode-value [mode : (& cli.CliBackendMode)]) : json.Json
  (json.JsonString
    (cli.cli-option-backend-mode-name (cli.clone-cli-backend-mode mode))))

(define (config-emit-values
  [output : (&mut ConfigOutput)]
  [resolved : (& resolved load.ResolvedCompilerConfig)]) : unit
  (let
    [values : (& resolved load.ResolvedCompilerValues) (& resolved.values)]
    [origins : (& resolved load.ResolvedCompilerOrigins) (& resolved.origins)]
    (config-emit-resolved-ref
      output
      "target"
      (config-target-value (& values.target))
      (& origins.target)
      false)
    (config-emit-resolved-ref
      output
      "profile"
      (json.JsonString
        (pkg_profile.package-profile-name
          (pkg_profile.clone-package-profile (& values.profile))))
      (& origins.profile)
      false)
    (config-emit-resolved-ref
      output
      "opt-level"
      (config-opt-value values.opt-level)
      (& origins.opt-level)
      false)
    (config-emit-resolved-ref
      output
      "backend-mode"
      (config-backend-mode-value (& values.backend-mode))
      (& origins.backend-mode)
      false)
    (config-emit-resolved-ref
      output
      "debug"
      (json.JsonBool values.debug)
      (& origins.debug)
      false)
    (config-emit-list output "cfg" (& values.cfgs) (& origins.cfgs))
    (config-emit-list
      output
      "stdlib-root"
      (& resolved.stdlib-bindings)
      (& origins.stdlib-roots))))

(define (config-emit-shadowed-profile
  [output : (&mut ConfigOutput)]
  [options : (& cli.CliCompileOptions)]
  [settings : (& load.CompilerPkgSettings)]
  [profile : (& load.CompilerPkgOverrides)]) : unit
  (config-emit-when
    (and options.has-target settings.has-target)
    output
    "target"
    (config-target-value (& settings.target))
    ManifestProject
    true)
  (config-emit-when
    (and options.has-opt-level (>= profile.opt-level 0))
    output
    "opt-level"
    (config-opt-value profile.opt-level)
    ManifestProfile
    true)
  (config-emit-when
    (and options.has-debug profile.has-debug)
    output
    "debug"
    (json.JsonBool profile.debug)
    ManifestProfile
    true)
  (config-emit-when
    (and options.has-backend-mode profile.has-backend-mode)
    output
    "backend-mode"
    (config-backend-mode-value (& profile.backend-mode))
    ManifestProfile
    true))

(define (config-origin-builtin? [origin : (& load.ResolvedCompilerOrigin)]) : bool
  (match origin
    [(Builtin) true]
    [_ false]))

(define (config-emit-shadowed-defaults
  [output : (&mut ConfigOutput)]
  [resolved : (& resolved load.ResolvedCompilerConfig)]
  [default-opt : i64]) : unit
  (let
    [origins : (& resolved load.ResolvedCompilerOrigins) (& resolved.origins)]
    (config-emit-when
      (not (config-origin-builtin? (& origins.target)))
      output
      "target"
      (config-target-value (& (target_cfg.compiler-target-cfg-host)))
      Builtin
      true)
    (config-emit-when
      (not (config-origin-builtin? (& origins.profile)))
      output
      "profile"
      (json.JsonString "dev")
      Builtin
      true)
    (config-emit-when
      (not (config-origin-builtin? (& origins.opt-level)))
      output
      "opt-level"
      (config-opt-value default-opt)
      Builtin
      true)
    (config-emit-when
      (not (config-origin-builtin? (& origins.debug)))
      output
      "debug"
      (json.JsonBool false)
      Builtin
      true)
    (config-emit-when
      (match (& origins.backend-mode)
        [(OptimizationDefault) false]
        [_ true])
      output
      "backend-mode"
      (config-backend-mode-value
        (&
          (cli.cli-compile-options-backend-mode
            Sse2
            false
            resolved.values.opt-level)))
      OptimizationDefault
      true)))

(define (config-emit-user
  [output : (&mut ConfigOutput)]
  [key : String]
  [value : json.Json]
  [fallback : json.Json]
  [configured : bool]
  [verbose : bool]) : unit
  (if configured
    (begin
      (config-emit
        output
        (string.copy (& key))
        value
        "user"
        "machine-local user configuration"
        false
        (json.member-list-empty))
      (config-emit-when verbose output key fallback Builtin true))
    (config-emit-resolved output key fallback Builtin false)))

(define (config-emit-native-tool
  [output : (&mut ConfigOutput)]
  [key : String]
  [reason : (& str)]) : unit
  (let
    [origin : String
      (cond
        [(or
            (string.eq reason "target default")
            (string.eq reason "in-process Linux assembler")
            (string.eq reason "in-process Windows assembler"))
          "builtin"]
        [(string.eq reason "MSVC toolchain discovery") "derived"]
        [else "environment"])]
    (config-emit
      output
      key
      (json.JsonString "<redacted>")
      origin
      (string.copy reason)
      false
      (json.member-list-empty))))

(define (config-emit-native-tools
  [output : (&mut ConfigOutput)]
  [paths : (& cli.CompilerInvocationPaths)]
  [target : target_cfg.CompilerTargetCfg]
  [package : bool]) : unit
  (let
    [tools : native_tools.SourceToolBindings
      (native_tools.bindings (& paths.native-tools) target)]
    (config-emit-native-tool output "assembler" (& tools.origins.assembler))
    (config-emit-native-tool output "linker" (& tools.origins.linker))
    (unless
      (string.eq (& tools.origins.crt-linker) "unused on Windows")
      (config-emit-native-tool output "crt-linker" (& tools.origins.crt-linker)))
    (when
      package
      (config-emit-native-tool output "archiver" (& tools.origins.archiver))
      (config-emit
        output
        "git"
        (json.JsonString "<redacted>")
        "derived"
        "native tool lookup"
        false
        (json.member-list-empty)))))

(define (config-emit-operational
  [output : (&mut ConfigOutput)]
  [paths : (& paths cli.CompilerInvocationPaths)]
  [deps-only : bool]
  [verbose : bool]) : unit
  (let
    [user : user_config.UserConfig (user_config.user-config-values)]
    [sysroot : (& paths cli.TliSysrootOptions) (& paths.sysroot)]
    (config-emit-user
      output
      "jobs"
      (json.i64->number user.jobs)
      (json.JsonString "unlimited")
      (> user.jobs 0)
      verbose)
    (config-emit-user
      output
      "colour"
      (json.JsonString (string.copy (& user.colour)))
      (json.JsonString "never")
      (not (string.eq (& user.colour) ""))
      verbose)
    (config-emit-user
      output
      "verbosity"
      (json.JsonString (string.copy (& user.verbosity)))
      (json.JsonString "normal")
      (not (string.eq (& user.verbosity) ""))
      verbose)
    (config-emit-user
      output
      "cache-dir"
      (config-text-value (& user.cache-dir) false)
      (json.JsonString "target/typelisp/cache/packages/v2")
      (not (string.eq (& user.cache-dir) ""))
      verbose)
    (config-emit-user
      output
      "github-origin"
      (json.JsonString (string.copy (& user.github-origin)))
      (json.JsonString "https://github.com:443")
      (not (string.eq (& user.github-origin) ""))
      verbose)
    (let
      [explicit? : bool (not (string.eq (& sysroot.explicit-root) ""))]
      [environment? : bool (not (string.eq (& sysroot.environment-root) ""))]
      (config-emit
        output
        "sysroot"
        (cond
          [sysroot.disabled (json.JsonString "disabled")]
          [explicit?
            (config-text-value
              (&
                (cli.compiler-invocation-path
                  (& sysroot.explicit-root)
                  (& paths.cwd)))
              false)]
          [environment? (json.JsonString "<redacted>")]
          [else (json.JsonString "auto")])
        (cond
          [(or sysroot.disabled explicit?) "cli"]
          [environment? "environment"]
          [else "builtin"])
        (cli.compiler-invocation-origin paths Sysroot)
        false
        (json.member-list-empty))
      (when
        (and verbose sysroot.disabled explicit?)
        (config-emit
          output
          "sysroot"
          (config-text-value
            (&
              (cli.compiler-invocation-path
                (& sysroot.explicit-root)
                (& paths.cwd)))
            false)
          "cli"
          "--sysroot"
          true
          (json.member-list-empty))))
    (when
      (and
        verbose
        (or sysroot.disabled (not (string.eq (& sysroot.explicit-root) "")))
        (not (string.eq (& sysroot.environment-root) "")))
      (config-emit
        output
        "sysroot"
        (json.JsonString "<redacted>")
        "environment"
        "TYPELISP_SYSROOT"
        true
        (json.member-list-empty)))
    (let
      [remap? : bool (not (string.eq (& paths.debug-path-remap) ""))]
      [lazy-origin : String (cli.compiler-invocation-origin paths LazyImports)]
      [lazy-default? : bool (string.eq (& lazy-origin) "compiler default")]
      [temp-origin : String
        (cli.compiler-invocation-origin paths TemporaryRoot)]
      [temp-default? : bool (string.eq (& temp-origin) "host default")]
      (config-emit
        output
        "remap-path-prefix"
        (if remap?
          (json.JsonString "<redacted>")
          json.JsonNull)
        (if remap?
          "environment"
          "builtin")
        (cli.compiler-invocation-origin paths DebugPathRemap)
        false
        (json.member-list-empty))
      (config-emit
        output
        "temporary-root"
        (config-text-value (& paths.temp-root) (not temp-default?))
        (if temp-default?
          "builtin"
          "environment")
        temp-origin
        false
        (json.member-list-empty))
      (config-emit
        output
        "lazy-imports"
        (if lazy-default?
          (json.JsonBool paths.lazy-imports)
          (json.JsonString "<redacted>"))
        (if lazy-default?
          "builtin"
          "environment")
        lazy-origin
        false
        (json.member-list-empty)))
    (config-emit-resolved
      output
      "package-policy"
      (json.JsonString
        (pkg_policy.package-policy-name (& paths.package-policy)))
      (if (pkg_policy.package-policy-given? (& paths.package-policy))
        Invocation
        Builtin)
      false)
    (config-emit-resolved
      output
      "deps-only"
      (json.JsonBool deps-only)
      (if deps-only
        Invocation
        Builtin)
      false)))

(define (config-emit-link
  [output : (&mut ConfigOutput)]
  [link : (& link build_run.SourceToolLinkInputs)]
  [verbose : bool]
  [package : bool]) : unit
  (let
    [origins : (& link build_run.SourceToolLinkOrigins) (& link.origins)]
    [kinds : (& link (__tl_dyn-array String)) (& origins.kinds.slots)]
    [values : (& link (__tl_dyn-array String)) (& origins.values.slots)]
    [reasons : (& link (__tl_dyn-array String)) (& origins.declared-by.slots)]
    (when (= (array-length kinds) 0) (config-empty-list output "native-link"))
    (for [index (iterator.range 0 (array-length kinds))]
      (let
        [kind : (& link str) (& (array-ref kinds index))]
        [value : (& link str) (& (array-ref values index))]
        [reason : (& link str) (& (array-ref reasons index))]
        [duplicate : bool false]
        (when
          package
          (for [earlier (iterator.range 0 index)]
            (when
              (and
                (string.eq kind (& (array-ref kinds earlier)))
                (string.eq value (& (array-ref values earlier))))
              (set! duplicate true))))
        (when
          (or verbose (not duplicate))
          (config-emit
            output
            (str_cat.str-cat-scoped "link-" kind)
            (config-text-value value (string.eq kind "arg"))
            (cond
              [(not package) "cli"]
              [(or
                  (string.contains reason " field `linux-")
                  (string.contains reason " field `windows-"))
                "manifest-target"]
              [else "manifest-project"])
            (string.copy reason)
            duplicate
            (json.member-list-empty)))))))

(define (config-emit-document
  [command : String]
  [output : ConfigOutput]
  [context : String]
  [verbose : bool]) : unit
  (when
    output.structured
    (let
      [tail : json.JsonMemberSeq
        (if verbose
          (json.member-cons
            "shadowed"
            (json.JsonArray (box (json.vec-to-list output.shadowed)))
            (json.member-list-empty))
          (json.member-list-empty))]
      [document : json.Json
        (json.JsonObject
          (box
            (json.member-cons
              "schema_version"
              (json.i64->number 1)
              (json.member-cons
                "command"
                (json.JsonString command)
                (json.member-cons
                  "context"
                  (json.JsonString context)
                  (json.member-cons
                    "settings"
                    (json.JsonArray (box (json.vec-to-list output.settings)))
                    tail))))))]
      (io.print-format "{}\n" (json.stringify document)))))

(define (config-lint-origin-text [origin : (& lint_policy.LintPolicyOrigin)]) : String
  (if (= origin.start-line 0)
    (string.copy (& origin.reason))
    (str_cat.str-cat
      (config-redact (& origin.path) false)
      ":"
      (string.int->string origin.start-line)
      ":"
      (string.int->string origin.start-column)
      "-"
      (string.int->string origin.end-line)
      ":"
      (string.int->string origin.end-column)
      " "
      (config-redact (& origin.reason) false))))

(define (config-emit-lint
  [output : (&mut ConfigOutput)]
  [key : String]
  [value : json.Json]
  [origin : (& lint_policy.LintPolicyOrigin)]
  [directory : (& str)]
  [shadowed : bool]) : unit
  (let
    [file : String
      (if (string.eq origin.path "")
        ""
        (load.compiler-load-root-relative-path directory (& origin.path)))]
    [location : lint_policy.LintPolicyOrigin
      (lint_policy.clone-lint-policy-origin origin)]
    (set! location.path (config-redact (& file) false))
    (config-emit
      output
      key
      value
      (config-redact (& origin.source) false)
      (config-lint-origin-text (& location))
      shadowed
      (if (= origin.start-line 0)
        (json.member-list-empty)
        (json.member-cons
          "path"
          (json.JsonString location.path)
          (json.member-cons
            "start_line"
            (json.i64->number origin.start-line)
            (json.member-cons
              "start_column"
              (json.i64->number origin.start-column)
              (json.member-cons
                "end_line"
                (json.i64->number origin.end-line)
                (json.member-cons
                  "end_column"
                  (json.i64->number origin.end-column)
                  (json.member-list-empty))))))))))

(define (config-lint-error
  [origin : (& lint_policy.LintPolicyOrigin)]
  [message : (& str)]) : unit
  (let
    [code : diag.CompilerCommandDiagnosticCode
      (diag.compiler-diagnostic-package-code ManifestValidation)]
    (when
      (events.machine?)
      (if (> origin.start-line 0)
        (diag.compiler-diagnostic-emit!
          (&
            (diag.compiler-diagnostic-package
              ManifestValidation
              (diag.compiler-diagnostic-from-ast-span
                (config-redact (& origin.path) false)
                (ast.ast-source-span
                  origin.start-line
                  origin.start-column
                  origin.end-line
                  origin.end-column)
                (config-redact message false))))
          "config")
        (events.report-error
          (str_cat.str-cat
            (config-lint-origin-text origin)
            ": "
            (config-redact message false))))
      (return unit))
    (io.print-error
      (str_cat.str-cat
        "error["
        code.code
        "]: "
        (config-lint-origin-text origin)
        ": "
        (config-redact message false)))))

(define (config-report-lint-errors
  [structured : bool]
  [resolved : (& lint_config.ResolvedLintConfig)]) : bool
  (when
    (and
      structured
      (> (+ resolved.errors.len resolved.policy.diagnostics.len) 0))
    (events.enable! false))
  (for [i (iterator.range 0 resolved.errors.len)]
    (config-lint-error
      (& (array-ref resolved.errors.slots i).origin)
      (match (array-ref resolved.errors.slots i).kind
        [(MissingBaseline)
          (str_cat.str-cat
            (string.copy (& (array-ref resolved.errors.slots i).message))
            ": "
            (config-redact (& resolved.baseline.logical) false))]
        [_ (string.copy (& (array-ref resolved.errors.slots i).message))])))
  (for [i (iterator.range 0 resolved.policy.diagnostics.len)]
    (config-lint-error
      (& (array-ref resolved.policy.diagnostics.slots i).origin)
      (& (array-ref resolved.policy.diagnostics.slots i).message)))
  (> (+ resolved.errors.len resolved.policy.diagnostics.len) 0))

(define (config-lint-level [level : (& lint_core.LintLevel)]) : json.Json
  (json.JsonString
    (match level
      [(Allow) "allow"]
      [(Warn) "warn"]
      [(Deny) "deny"]
      [(Forbid) "forbid"])))

(define (config-show-lint
  [resolved : lint_config.ResolvedLintConfig]
  [context : String]
  [structured : bool]
  [verbose : bool]) : i64
  (let
    [output : ConfigOutput (ConfigOutput structured (jvec.new) (jvec.new))]
    [directory : String (load.compiler-load-dirname (& resolved.manifest))]
    (when (config-report-lint-errors structured (& resolved)) (return 1))
    (unless
      structured
      (io.print-format "lint ({})\n" (string.copy (& context))))
    (config-emit-values (&mut output) (& resolved.compiler))
    (if (string.eq (& context) "source")
      (config-emit
        (&mut output)
        "source"
        (config-text-value (& resolved.source) false)
        "cli"
        "explicit source file"
        false
        (json.member-list-empty))
      (config-emit
        (&mut output)
        "package"
        (config-text-value (& resolved.package) false)
        "project"
        (config-redact
          (&
            (load.compiler-load-root-relative-path
              (& directory)
              (& resolved.manifest)))
          false)
        false
        (json.member-list-empty)))
    (for [i (iterator.range 0 resolved.policy.decisions.len)]
      (let
        [decision (& (array-ref resolved.policy.decisions.slots i))]
        (config-emit-lint
          (&mut output)
          (str_cat.str-cat "lint.rule." (string.copy (& decision.rule-id)))
          (config-lint-level (& decision.level))
          (& decision.origin)
          (& directory)
          false)))
    (when
      verbose
      (for [i (iterator.range 0 resolved.policy.trace.len)]
        (let
          [entry (& (array-ref resolved.policy.trace.slots i))]
          [key : String
            (match entry.outcome
              [(Inactive)
                (match (&
                  (array-ref
                    resolved.policy.assignments.slots
                    entry.assignment-index).subject)
                  [(Rule id) (str_cat.str-cat "lint.rule." (string.copy id))]
                  [(Group id) (str_cat.str-cat "lint.group." (string.copy id))])]
              [_ (str_cat.str-cat "lint.rule." (string.copy (& entry.rule-id)))])]
          [shadowed : bool
            (match entry.outcome
              [(Applied)
                (match (lint_policy.lint-policy-decision-find
                  (& resolved.policy)
                  (& entry.rule-id))
                  [(Found winner)
                    (!= entry.assignment-index winner.assignment-index)]
                  [_ false])]
              [(Rejected) false]
              [_ true])]
          (when
            shadowed
            (let
              [origin (lint_policy.clone-lint-policy-origin (& entry.origin))]
              (set!
                origin.reason
                (str_cat.str-cat
                  origin.reason
                  ", "
                  (string.copy (& entry.reason))))
              (config-emit-lint
                (&mut output)
                key
                (config-lint-level (& entry.requested-level))
                (& origin)
                (& directory)
                true))))))
    (let
      [base (& resolved.baseline)]
      (config-emit-lint
        (&mut output)
        "lint.baseline.mode"
        (json.JsonString (lint_schema.baseline-mode-name (& base.mode)))
        (& base.mode-origin)
        (& directory)
        false)
      (config-emit-lint
        (&mut output)
        "lint.baseline.path"
        (config-text-value
          (&
            (if (string.eq base.bound-path "")
              ""
              (load.compiler-load-root-relative-path
                (& directory)
                (& base.bound-path))))
          (or
            (config-contains-url? (& base.logical) "")
            (config-contains-url? (& base.bound-path) "")))
        (& base.origin)
        (& directory)
        false))
    (config-emit-lint
      (&mut output)
      "remap-path-prefix"
      (if (string.eq resolved.remap.from "")
        json.JsonNull
        (json.JsonString "<redacted>"))
      (& resolved.remap-origin)
      (& directory)
      false)
    (config-emit-lint
      (&mut output)
      "lint.check"
      (json.JsonBool resolved.legacy-check)
      (& resolved.check-origin)
      (& directory)
      false)
    (config-emit-document "lint" output context verbose)
    0))

(define (config-show
  [resolved : load.ResolvedCompilerConfig]
  [options : (& cli.CliCompileOptions)]
  [link : build_run.SourceToolLinkInputs]
  [context : String]
  [location : String]
  [explicit-location : bool]
  [out-path : String]
  [deps-only : bool]
  [structured : bool]
  [verbose : bool]
  [settings : (& load.CompilerPkgSettings)]
  [lint : bool]
  [flags : (& lint_config.LintCompatibility)]
  [package-name : String]) : i64
  (let
    [output : ConfigOutput (ConfigOutput structured (jvec.new) (jvec.new))]
    [package : bool (string.eq (& context) "package")]
    (when
      lint
      (return
        (config-show-lint
          (lint_config.resolve-lint-config
            settings
            resolved
            package-name
            (if package
              (string.copy (& location))
              "")
            (if package
              ""
              (string.copy (& location)))
            (& options.paths.cwd)
            (& options.paths.debug-path-remap)
            true
            flags)
          context
          structured
          verbose)))
    (unless
      structured
      (io.print-format "build ({})\n" (string.copy (& context))))
    (config-emit
      (&mut output)
      (if package
        "manifest"
        "source")
      (config-text-value (& location) false)
      (if explicit-location
        "cli"
        "builtin")
      (cond
        [(not package) "explicit source file"]
        [explicit-location "explicit package manifest"]
        [else "nearest package manifest"])
      false
      (json.member-list-empty))
    (config-emit-values (&mut output) (& resolved))
    (config-emit-operational (&mut output) (& options.paths) deps-only verbose)
    (config-emit-native-tools
      (&mut output)
      (& options.paths)
      (target_cfg.clone-compiler-target-cfg (& resolved.values.target))
      package)
    (unless
      package
      (let
        [default-out? : bool (string.eq (& out-path) "")]
        (config-emit-resolved
          (&mut output)
          "output"
          (if default-out?
            (config-text-value
              (&
                (build_run.source-tool-default-output
                  (string.copy (& location))
                  (build_run.source-tool-backend-target
                    (target_cfg.clone-compiler-target-cfg
                      (& resolved.values.target)))))
              false)
            (config-text-value (& out-path) false))
          (if default-out?
            Builtin
            Invocation)
          false)))
    (config-emit-link (&mut output) (& link) verbose package)
    (when
      verbose
      (when
        package
        (config-emit-shadowed-profile
          (&mut output)
          options
          settings
          (match resolved.values.profile
            [(Dev) (& settings.dev)]
            [(Release) (& settings.release)])))
      (config-emit-shadowed-lists
        (&mut output)
        options
        (& resolved)
        (& settings.project)
        (match resolved.values.target
          [(Linux) (& settings.linux)]
          [(Windows) (& settings.windows)]))
      (config-emit-shadowed-defaults
        (&mut output)
        (& resolved)
        (if package
          (pkg_profile.package-profile-opt-level (& resolved.values.profile))
          (optimize.compiler-optimize-default-level))))
    (config-emit-document "build" output context verbose)
    0))

;; Errors config show raises itself name the command. Shared option parsers
;; and validators bring their own prefix or diagnostic code.
(define (config-show-fail! [args : (&mut cli.CliArgs)] [message : (& str)])
  (:cold) : unit
  (cli.cli-args-fail! args (str_cat.str-cat "config show: " message)))

(define (config-show-args-error [args : (& cli.CliArgs)]) : String
  (str_cat.str-cat args.error "\n"))

(define (config-show-command-error [structured : bool] [message : (& str)]) : i64
  (when structured (events.enable! false))
  (events.report-error message)
  1)

(define (config-lint-json-requested? [args : (& cli.CliArgs)] [start : i64]) : bool
  ;; Parsing can fail before the output flags. Skip operands using the same
  ;; option schema so a path named --lint or --format cannot change the mode.
  (let
    [index start]
    [lint false]
    [format : String ""]
    (while (< index args.count)
      (let
        [arg (cli.cli-args-at args index)]
        (when (string.eq (& arg) "--") (break))
        (match (cli.cli-option-lookup (& args.specs) (& arg))
          [(Found name arity)
            (when (string.eq (& name) "--lint") (set! lint true))
            (when
              (and
                (string.eq (& name) "--format")
                (string.eq (& format) "")
                (< (+ index 1) args.count))
              (set! format (cli.cli-args-at args (+ index 1))))
            ;; The parser never takes a flag as a --profile value, so the
            ;; scan must not consume one either.
            (if (and
              (cli.cli-option-rejects-flag-value? (& name))
              (< (+ index 1) args.count)
              (cli.cli-flag? (& (cli.cli-args-at args (+ index 1)))))
              (+= index 1)
              (+= index (+ arity 1)))]
          [(None) (+= index 1)])))
    (and lint (string.eq (& format) "json"))))

(define (config-set-once
  [current : String]
  [args : (&mut cli.CliArgs)]
  [option : String]) : String
  (if (string.eq (& current) "")
    (cli.cli-args-value args)
    (begin
      (config-show-fail!
        args
        (& (str_cat.str-cat option " was provided more than once")))
      current)))

(define (config-run-from [start : i64] [count : i64]) : i64
  (unless
    (and (< start count) (string.eq (io.arg start) "show"))
    (events.report-error "config: expected 'show'\n")
    (return 1))
  (let
    [args : cli.CliArgs
      (cli.cli-args
        "config show"
        (str_cat.str-cat
          (build_run.build-package-cli-options)
          " "
          (build_run.build-link-cli-options)
          " --format <human|json> --verbose --deps-only --lint --deprecated-string-concat --redundant-function-name --redundant-begin --manual-result-propagation --name-case --check --baseline <file> --generate-baseline <file> --baseline-ratchet <report|stale>")
        (+ start 1)
        count)]
    [options : cli.CliCompileOptions (cli.cli-compile-options)]
    [source : String ""]
    [manifest-path : String ""]
    [out-path : String ""]
    [deps-only : bool false]
    [format : String ""]
    [lint : bool false]
    [baseline-options (baseline.options)]
    [flags : lint_config.LintCompatibility (lint_config.lint-compatibility)]
    [verbose : bool false]
    [link : build_run.SourceToolLinkInputs
      (build_run.source-tool-link-inputs-empty)]
    (while (cli.cli-args-next! (&mut args))
      (cond
        [(tli.tli-sysroot-option! (&mut options.paths.sysroot) (&mut args))
          unit]
        [(cli.cli-compile-option! (&mut options) (&mut args)) unit]
        [(cli.cli-package-option! (&mut options) (&mut args)) unit]
        [(string.eq (& args.name) "--format")
          (set! format (config-set-once format (&mut args) "--format"))
          (unless
            (or (string.eq (& format) "human") (string.eq (& format) "json"))
            (config-show-fail! (&mut args) "--format must be human or json"))]
        [(string.eq (& args.name) "--lint") (set! lint true)]
        [(baseline.option! (&mut baseline-options) (&mut args)) unit]
        [(lint_config.compatibility-option! (&mut flags) (& args.name)) unit]
        [(string.eq (& args.name) "--verbose") (set! verbose true)]
        [(string.eq (& args.name) "--deps-only") (set! deps-only true)]
        [(string.eq (& args.name) "--manifest-path")
          (set!
            manifest-path
            (config-set-once manifest-path (&mut args) "--manifest-path"))]
        [(string.eq (& args.name) "-o")
          (set! out-path (config-set-once out-path (&mut args) "-o"))]
        [(build_run.build-link-option! (&mut link) (& args)) unit]
        [(cli.cli-flag? (& args.arg))
          (config-show-fail! (&mut args) "unknown option")]
        [(string.eq (& source) "") (set! source (string.copy (& args.arg)))]
        [else (config-show-fail! (&mut args) "accepts only one source file")]))
    (when
      args.failed
      (return
        (config-show-command-error
          (config-lint-json-requested? (& args) (+ start 1))
          (& (config-show-args-error (& args))))))
    (unless
      (string.eq (& source) "")
      (cli.cli-option-validate-target-cfg! (&mut args) (& options) true))
    (when
      (and
        (not lint)
        (or
          flags.deprecated-string-concat
          flags.redundant-function-name
          flags.redundant-begin
          flags.manual-result-propagation
          flags.name-case
          flags.check
          (not (string.eq (& baseline-options.path) ""))
          (not (string.eq (& baseline-options.ratchet) ""))))
      (config-show-fail! (&mut args) "lint options require --lint"))
    (baseline.validate-override! (& baseline-options) (&mut args))
    (set! flags.baseline (baseline.override (& baseline-options)))
    (when
      args.failed
      (return
        (config-show-command-error
          (and lint (string.eq (& format) "json"))
          (& (config-show-args-error (& args))))))
    (let
      [structured : bool (string.eq (& format) "json")]
      [explicit-manifest : bool (not (string.eq (& manifest-path) ""))]
      (if (not (string.eq (& source) ""))
        (if (or
          explicit-manifest
          deps-only
          (cli.cli-package-mode-options? (& options)))
          (config-show-command-error
            (and structured lint)
            "config show: cannot combine a source file with package options\n")
          (config-show
            (load.compiler-resolve-source-config (& options))
            (& options)
            link
            "source"
            source
            true
            out-path
            false
            structured
            verbose
            (& (load.compiler-pkg-settings-empty))
            lint
            (& flags)
            ""))
        (if (or
          (not (string.eq (& out-path) ""))
          (> (array-length link.origins.kinds.slots) 0))
          (config-show-command-error
            (and structured lint)
            "config show: output and native link options require a source file\n")
          (match (load.compiler-load-select-manifest-path
            manifest-path
            explicit-manifest)
            [(CompilerLoadNoPath)
              (config-show-command-error
                (and structured lint)
                (str_cat.str-cat
                  (load.compiler-load-render-package-diagnostic
                    (load.compiler-load-missing-package-manifest-diagnostic
                      "could not find typelisp.pkg from '.' or any parent directory"))
                  "\n"))]
            [(CompilerLoadSomePath path)
              (match (load.compiler-load-read-manifest (& path))
                [(Err diagnostic)
                  (when (and structured lint) (events.enable! false))
                  (when
                    (events.machine?)
                    (let
                      [safe
                        (diag.clone-compiler-diagnostic (& (deref diagnostic)))]
                      (set! safe.primary.path (config-redact (& path) false))
                      (set!
                        safe.message
                        (config-manifest-error-detail (& safe.message) (& path)))
                      (diag.compiler-diagnostic-emit! (& safe) "config"))
                    (return 1))
                  (events.report-error
                    (str_cat.str-cat
                      "error["
                      (diag.compiler-diagnostic-code-or-empty
                        (& (deref diagnostic)))
                      "]: invalid package manifest: "
                      (config-redact (& path) false)
                      ":"
                      (string.int->string
                        (diag.compiler-diagnostic-line (& (deref diagnostic))))
                      ":"
                      (string.int->string
                        (diag.compiler-diagnostic-col (& (deref diagnostic))))
                      ": "
                      (config-manifest-error-detail
                        (diag.compiler-diagnostic-message-ref
                          (& (deref diagnostic)))
                        (& path))
                      "\n"))
                  1]
                [(Ok manifest)
                  (let
                    [directory : String (load.compiler-load-dirname (& path))]
                    [resolved : load.ResolvedCompilerConfig
                      (load.compiler-pkg-resolve-root-config
                        (& manifest.settings)
                        (& directory)
                        (& options))]
                    [link-inputs : build_run.SourceToolLinkInputs
                      (build_run.build-package-manifest-link-inputs
                        (& manifest.link)
                        (& directory)
                        (&
                          (build_run.build-package-link-owner
                            (& (config-redact (& manifest.name) false))
                            (& (config-redact (& path) false))))
                        (build_run.source-tool-backend-target
                          (target_cfg.clone-compiler-target-cfg
                            (& resolved.values.target))))]
                    (match (load.compiler-resolved-target-cfg-conflict
                      (& resolved.values))
                      [(None) unit]
                      [(OpposingAlias alias target required-target)
                        (when (and structured lint) (events.enable! false))
                        (let
                          [diagnostic
                            (load.compiler-package-target-cfg-diagnostic
                              (& path)
                              alias
                              target
                              required-target)]
                          (if (events.machine?)
                            (begin
                              (set!
                                diagnostic.primary.path
                                (config-redact (& path) false))
                              (diag.compiler-diagnostic-emit!
                                (& diagnostic)
                                "config"))
                            (build_run.source-tool-report-package-diagnostic
                              diagnostic)))
                        (return 1)])
                    (config-show
                      resolved
                      (& options)
                      link-inputs
                      "package"
                      path
                      explicit-manifest
                      ""
                      deps-only
                      structured
                      verbose
                      (& manifest.settings)
                      lint
                      (& flags)
                      manifest.name))])]))))))

(test
  config-preserves-quoted-recovery-paths
  (let
    [path : String "C:/work/pkg/typelisp.pkg"]
    [image : String
      "package-lock transaction recovery failed for 'C:/work\\pkg/.typelisp-package-edit/image.2': expected a regular file"]
    (unless
      (and
        (string.eq (config-manifest-error-detail (& image) (& path)) (& image))
        (string.eq
          (config-manifest-error-detail
            "bad field at 'C:/work/pkg/typelisp.pkg': https:/example.invalid/secret"
            (& path))
          "<redacted>"))
      (io.panic "config: recovery path or URL redaction changed"))))