(import cli_event_core as events)
(import cli_option_core as cli_option)

;; main.tl - Unified pure-TypeLisp toolchain dispatcher (the package entry).
;;
;; A single self-hosted entry point that dispatches every toolchain subcommand
;; in-process. Each command's logic lives in a main-free `*_cli_core.tl` (or
;; `*_driver_core.tl`) module, so this file only routes. Built as the package
;; binary (`typelisp build`), it is then invoked as:
;;
;;   typelisp <command> <args...>
;;
;; Recognized commands: assemble, build, run, check, fmt, lint, test, doc, compile, clean,
;; expand, explain, inspect, repl, lsp, new, and init. The command name is `(io.arg 1)`;
;; each `*-run-from` entry parses its own arguments starting at index 2.
;;
;; This is the shipped Rust-free stage0 dispatcher: the toolchain
;; needs neither a host-language compiler driver nor per-command driver
;; recompilation. Every command shares the single full typechecker frontend
;; (`compiler_check_core` ->
;; `compiler_typecheck_api`), so `check` does the same macro-expansion and
;; specialization as build/run/test.
(cfg
  compiler-arena-sanitizer
  (extern (cli-arena-sanitize-enable) : unit (:symbol "tl_arena_sanitize_enable")))

(import stdlib.str_cat_runtime as str_cat)
(cfg
  compile-startup-profile
  (import compiler_startup_profile as startup_profile))
(import stdlib.io)
(import compiler_build_identity as build_identity)
(import build_cli_core)
(import build_run_core)
(import config_cli_core)
(import user_config_core as user_config)
(import run_cli_core)
(import check_cli_core)
(import format_cli_core)
(import lint_driver_core)
(import test_cli_core)
(import doc_cli_core)
(import compile_cli_core)
(import clean_cli_core)
(import cache_cli_core as cache_cli)
(import expand_cli_core)
(import explain_cli_core)
(import inspect_cli_core)
(import repl_cli_core)
(import scaffold_cli_core)
(import lsp_frame_core)
(import stdlib.string)

(cfg
  stage0-build-version
  (include-str cli-build-date "../target/build-stage0/build-date.txt"))

(cfg
  (not stage0-build-version)
  (define cli-build-date : String
    "unknown"))

(define (cli-argc)
  (:cold) : i64
  (io.arg-count))

(define (cli-arg [index : i64])
  (:cold) : String
  (io.arg index))

(define (cli-err [text : (& text str)])
  (:cold) : unit
  (io.print-error text))

(define (cli-eq? [left : (& left str)] [right : (& right str)])
  (:cold) : bool
  (string.eq left right))

(define (cli-cat [left : (& left str)] [right : (& right str)])
  (:cold) : String
  (str_cat.str-cat-scoped left right))

;; Keeps the shipped stage0 help surface stable while individual commands route
;; through selfhost entry points. The unified selfhost CLI presents the same
;; help surface as the published stage0 driver.
(define (cli-help-text)
  (:cold) : String
  "Synopsis:
    typelisp - A typed Lisp/Scheme dialect with x86_64 backend

Usage:
    typelisp <command> [options]
    typelisp <command> --help

Commands:
    typelisp assemble       Assemble compiler output into an ELF or COFF object
    typelisp build          Build a source file or package artifact
    typelisp cache          Inspect the package cache
    typelisp check          Type check a source file or package
    typelisp clean          Remove build artifacts
    typelisp config         Show effective build configuration
    typelisp compile        Generate assembly or IR
    typelisp doc            Generate documentation or run doc tests
    typelisp expand         Show the checked expansion of a macro invocation
    typelisp explain        Explain a diagnostic code
    typelisp fmt            Format source files or a package
    typelisp init           Scaffold a package in the current directory
    typelisp inspect        Inspect a TypeLisp comptime image
    typelisp lint           Lint source files or a package
    typelisp lsp            Start stdio LSP diagnostics server
    typelisp new            Scaffold a new package directory
    typelisp repl           Start minimal stdio REPL
    typelisp run            Compile, link, and run a source file or package
    typelisp test           Run or check inline tests

Global Options:
    --help, -h                     Show root or command help
    --version                      Show the compiler build git hash and date

Common Command Options:
    --message-format <human|json>  Machine events for build, check, compile,
                                   doc, lint, run, new, init, clean, and cache
    --message-format json-telemetry  Include compiler timings and cache data for build, check, and compile
    --target <target>              linux-x86_64 or windows-x86_64
    --backend-mode <mode>          scalar, sse2, avx2, or avx512
    --manifest-path <file>         Package manifest path
    --stdlib-root <dir>            Search root for stdlib/... imports
    --opt-level <0|1|2|s>|-Os            Select optimizer level
    --debug, -g                    Emit source line and unwind debug information
    --backtrace                    Alias for --debug (includes fatal-backtrace metadata)
    --cfg <name>                   Enable a compile-time cfg predicate name

Environment:
    TYPELISP_STDLIB_ROOT           Optional fallback root before embedded stdlib
    TYPELISP_BACKTRACE             off, short, or full for backtrace-enabled binaries
    TYPELISP_REMAP_PATH_PREFIX     FROM=TO mapping for debug and fatal-site paths

Run `typelisp <command> --help` for command-specific usage.
")

(define (cli-cache-help-text) : String
  "Usage:
    typelisp cache location [options]
    typelisp cache status [options]

Commands:
    location  Show the effective package cache root
    status    Observe lock references, cache metadata, sizes and orphan entries

Options:
    --manifest-path <path>        Select a package manifest
    --message-format <human|json> Write schema-1 NDJSON with json

Both commands are read-only. Status observes metadata without verifying source integrity.
")

(define (cli-config-help-text) : String
  "Usage:
    typelisp config show [<file.tl> | --manifest-path <typelisp.pkg>] [options]

Summary:
    Explain what build would use. Without a source file, discover the nearest
    typelisp.pkg from the current directory.

Options:
    --lint                        Explain resolved lint policy and baseline
    --check                       Enable legacy enforcement in the lint view
    --name-case                   Enable name-case warnings in the lint view
    --redundant-begin             Enable redundant-begin warnings in the lint view
    --redundant-function-name     Enable redundant-function-name warnings in the lint view
    --deprecated-string-concat    Enable string-concat warnings in the lint view
    --format <human|json>          Output format (default human)
    --verbose                     Include shadowed assignments
    --manifest-path <file>        Select a package manifest
    --profile <dev|release>       Select the package build profile
    --release                     Alias for --profile release
    --target <target>             Select the build target
    --backend-mode <mode>         Select the backend
    --opt-level <0|1|2|s>, -Os     Select optimization
    --debug, -g, --backtrace       Enable debug info
    --cfg <name>                   Enable a compile-time cfg
    --stdlib-root <dir>            Add a stdlib search root
    --sysroot <dir>                Select a prebuilt stdlib sysroot
    --no-prebuilt-stdlib           Disable prebuilt stdlib lookup
    --locked, --update-lock        Select the package lock policy
    --deps-only                    Explain a dependency-only package build
    -o <exe>                       Select the source build output path
    --link-lib <name>              Link a named native library for source builds
    --link-search <dir>            Add a source linker search path
    --link-arg <arg>               Pass a raw source linker argument
")

(define (cli-build-help-text)
  (:cold) : String
  "Usage:
    typelisp build <file.tl> [-o <exe>] [--debug|-g|--backtrace] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--cfg <name>...]
    typelisp build [--manifest-path <typelisp.pkg>] [--deps-only] [--debug|-g|--backtrace] [--profile dev|release] [--release] [--locked|--update-lock] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--cfg <name>...]

Summary:
    Build a source file or package artifact.
    A cross build uses stdlib source when automatic discovery finds no target
    install. Closed non-debug builds can use the built-in PE and ELF linkers.

Options:
    --message-format <human|json|json-telemetry>  Write NDJSON events to stdout in JSON modes
    -o <exe>                       Source build executable output path
    --deps-only                    Build package dependencies without building the root package
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward
    --profile dev|release          Package build profile (default dev)
    --release                      Alias for --profile release
    --target <target>              linux-x86_64 or windows-x86_64
    --backend-mode <mode>          scalar, sse2, avx2, or avx512
    --opt-level <0|1|2|s>|-Os            Optimizer level (source default 1; package release 2, dev 0)
    --debug, -g                    Emit line tables and linker debug information
    --backtrace                    Alias for --debug (includes fatal-backtrace metadata)
    --locked                       Require matching typelisp.lock; do not rewrite
    --update-lock                  Refresh remote pins and rewrite typelisp.lock
    --link-lib <name>              Link a named native library for source builds
    --link-search <dir>            Add a native linker library search directory
    --link-arg <arg>               Pass a raw native linker argument
    --cfg <name>                   Enable a repeatable compile-time cfg predicate name
    --stdlib-root <dir>            Search root for stdlib/... imports
    --sysroot <dir>                Require the selected target bundle in this sysroot
    --no-prebuilt-stdlib           Skip prebuilt stdlib discovery
")

(define (cli-clean-help-text)
  (:cold) : String
  "Usage:
    typelisp clean [<file.tl>] [--manifest-path <typelisp.pkg>] [--dry-run]
    typelisp clean --experiments [--manifest-path <typelisp.pkg>] [--dry-run]

Summary:
    Remove source, package, or dedicated ad-hoc experiment artifacts.

Options:
    --dry-run                      List artifacts without deleting them
    --experiments                  Remove only target/exp at the package root
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward
    --message-format <human|json>  Write versioned NDJSON events to stdout in json mode
")

(define (cli-run-help-text)
  (:cold) : String
  "Usage:
    typelisp run <file.tl> [--debug|-g|--backtrace] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--cfg <name>...] [-- args...]
    typelisp run [--manifest-path <typelisp.pkg>] [--debug|-g|--backtrace] [--profile dev|release] [--release] [--locked|--update-lock] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--cfg <name>...] [-- args...]

Summary:
    Compile, link, and run a source file or package binary.

Options:
    --message-format <human|json>  Write NDJSON to stdout and program output to stderr in json mode
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward for package runs
    --profile dev|release          Package build profile (default dev)
    --release                      Alias for --profile release
    --locked                       Require matching typelisp.lock; do not rewrite
    --update-lock                  Refresh remote pins and rewrite typelisp.lock
    --target <target>              linux-x86_64 or windows-x86_64
    --backend-mode <mode>          scalar, sse2, avx2, or avx512
    --opt-level <0|1|2|s>|-Os            Optimizer level (source default 1; package release 2, dev 0)
    --debug, -g                    Emit line tables and linker debug information
    --backtrace                    Alias for --debug (includes fatal-backtrace metadata)
    --stdlib-root <dir>            Search root for stdlib/... imports
    --cfg <name>                   Enable a repeatable compile-time cfg predicate name
    --link-lib <name>              Link a named native library for source runs
    --link-search <dir>            Add a native linker library search directory for source runs
    --link-arg <arg>               Pass a raw native linker argument for source runs
")

(define (cli-check-help-text)
  (:cold) : String
  "Usage:
    typelisp check [<file.tl>] [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--target <target>] [--cfg <name>...] [--stdlib-root <dir>...]
    typelisp check --batch <inputs.txt> [--target <target>] [--cfg <name>...] [--stdlib-root <dir>...]

Summary:
    Type check a source file or package.

Options:
    --message-format <human|json|json-telemetry>  Write NDJSON events to stdout in JSON modes
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward
    --profile dev|release          Package dependency profile (default dev)
    --release                      Alias for --profile release
    --batch <file>                 Read newline-separated input paths and emit framed per-entry results
    --target <target>              linux-x86_64 or windows-x86_64
    --cfg <name>                   Enable a compile-time cfg predicate name
    --backend-mode <mode>          Validate scalar, sse2, avx2, or avx512; no code is emitted
    --opt-level <0|1|2|s>|-Os            Validate optimizer selection; no code is emitted
    --debug, -g, --backtrace        Accept debug selection; no code is emitted
    --stdlib-root <dir>            Search root for stdlib/... imports
")

(define (cli-fmt-help-text)
  (:cold) : String
  "Usage:
    typelisp fmt [<file.tl>...] [--check] [--manifest-path <typelisp.pkg>] [--target <target>] [--cfg <name>...] [--stdlib-root <dir>...]

Summary:
    Format source files or every source in a package.

Options:
    --check                        Report files that would change without writing them
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward
    --target <target>              Validate target; formatting retains all target branches
    --cfg <name>                   Accept cfg selection; every CST branch remains formatted
    --stdlib-root <dir>            Accepted but unused; formatting does not load imports
")

(define (cli-lint-help-text)
  (:cold) : String
  "Usage:
    typelisp lint [<file.tl>...] [--check] [--format <rich|flat>] [--deprecated-string-concat] [--redundant-function-name] [--redundant-begin] [--prefer-dotted-field] [--name-case] [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--target <target>] [--cfg <name>...] [--stdlib-root <dir>...] [--extra-tli <file>...]

Summary:
    Lint source files or every source in a package.

Options:
    --message-format <human|json>  Write versioned NDJSON events to stdout in json mode
    --check                        Exit non-zero when lint findings are present
    --format <rich|flat>           Rich source diagnostics (default) or stable line output
    --deprecated-string-concat     Enable staged string concat deprecation lint
    --redundant-function-name      Enable staged redundant module-prefix lint
    --redundant-begin              Enable staged redundant begin lint
    --prefer-dotted-field          Deprecated compatibility flag; dotted fields are required
    --name-case                    Enable staged declaration/binder casing lints
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward
    --profile dev|release          Package dependency profile (default dev)
    --release                      Alias for --profile release
    --target <target>              linux-x86_64 or windows-x86_64
    --cfg <name>                   Enable a compile-time cfg predicate name
    --backend-mode <mode>          Validate scalar, sse2, avx2, or avx512; no code is emitted
    --opt-level <0|1|2|s>|-Os            Validate optimizer selection; no code is emitted
    --debug, -g, --backtrace        Accept debug selection; no code is emitted
    --stdlib-root <dir>            Search root for stdlib/... imports
    --extra-tli <file>             Load dependency interfaces that match each file's cfg
")

(define (cli-test-help-text)
  (:cold) : String
  "Usage:
    typelisp test [--check] [--filter <substring>|--exact <name>] [--include-ignored] [--include-slow] [--shuffle [--seed <u64>]] [<file.tl>] [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--target <target>] [--cfg <name>...] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...]
    typelisp test [--check] [--filter <substring>|--exact <name>] [--include-ignored] [--include-slow] [--shuffle [--seed <u64>]] --batch <inputs.txt> [--combined] [--target <target>] [--cfg <name>...] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--prefix-cache-stats]
    typelisp test --list [--filter <substring>|--exact <name>] [--include-ignored] [--include-slow] [--shuffle [--seed <u64>]] [<file.tl>] [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--batch <inputs.txt>] [--cfg <name>...] [--stdlib-root <dir>...]

Summary:
    Run or typecheck inline `(test ...)` declarations.

Options:
    --check                        Typecheck inline tests without running them
    --filter <substring>           Select inline-test names and package integration paths containing text
    --exact <name>                 Select one complete inline-test name or package integration path
    --include-ignored              Run tests annotated with `(:ignore \"reason\")`
    --include-slow                 Run tests annotated with `(:slow)`
    --shuffle                      Shuffle selected tests and print the replay seed
    --seed <u64>                   Replay `--shuffle` with an unsigned 64-bit decimal seed
    --list                         List selected test names, locations, and states without running them
    --batch <file>                 Read newline-separated inline-test input paths; runs them unless --check
    --combined                     Compile a --batch run into one dispatched harness
    --isolation <process|in-process>  Run one child per case (default) or one suite per source
    --timeout-ms <N>               Per-case deadline in process mode (default 60000)
    --suite-timeout-ms <N>         Deadline for the whole inline test invocation
    --show-output <failures|all|none>  Show captured test streams (default failures)
    --fail-fast                    Stop launching cases after the first unexpected failure
    --prefix-cache-stats           Print typecheck prefix-cache stats for a batch
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward when no file is provided
    --profile dev|release          Package profile (default dev)
    --release                      Alias for --profile release
    --target <target>              linux-x86_64 or windows-x86_64
    --cfg <name>                   Enable a repeatable compile-time cfg predicate name
    --backend-mode <mode>          scalar, sse2, avx2, or avx512
    --opt-level <0|1|2|s>|-Os            Select selfhost test harness optimization
    --debug, -g                    Emit harness debug and fatal-backtrace metadata
    --backtrace                    Alias for --debug
    --stdlib-root <dir>            Search root for stdlib/... imports
")

(define (cli-doc-help-text)
  (:cold) : String
  "Usage:
    typelisp doc <file.tl> [<out.md>|-o <out.md>] [--stdlib-root <dir>...]
    typelisp doc [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--open] [--no-deps]
    typelisp doc -o <out.md> [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--stdlib-root <dir>...]
    typelisp doc --test [<file.tl>...] [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--stdlib-root <dir>...]
    typelisp doc --test --batch <inputs.txt> [--stdlib-root <dir>...] [--prefix-cache-stats]
    typelisp doc --html <file.tl> [<imported.tl>...] <out.html>
    typelisp doc --load <file.tl> <out.md> [--stdlib-root <dir>...]

Summary:
    Generate documentation or check TypeLisp fenced examples.

Options:
    -o <out.md>                    Preserve single-file Markdown output; omit for target/doc/index.html
    --open                         Open the generated local HTML index when a graphical session is available
    --no-deps                      Generate documentation for the root package only
    --test                         Check TypeLisp fenced examples in docs
    --batch <file>                 Read newline-separated doc-test input paths
    --prefix-cache-stats           Print typecheck prefix-cache stats for a batch
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward for package docs
    --profile dev|release          Dependency profile for package doctests (default dev)
    --release                      Alias for --profile release
    --stdlib-root <dir>            Search root for stdlib/... imports
    --message-format <human|json>  Write versioned NDJSON events to stdout in json mode

Output:
    Package docs default to the offline HTML site target/doc/index.html beside the manifest.
    Explicit -o remains deterministic single-file Markdown output and cannot be combined with --open.
")

(define (cli-compile-help-text)
  (:cold) : String
  "Usage:
    typelisp compile <file.tl> [-o <file>] [--debug|-g|--backtrace] [--emit-ir | --dump-ir [after-<pass>] | --emit-tli] [--verify-ir] [--trace-passes] [--pic | --no-entry] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--extra-tli <file>...] [--cfg <name>...] [--profile-allocations]
    typelisp compile --batch <input-output-list> [--debug|-g|--backtrace] [--no-entry] [--verify-ir] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--extra-tli <file>...] [--cfg <name>...] [--prefix-cache-stats] [--profile-allocations]
    typelisp compile --batch <artifact-list> --windows-coff-plan <result-plan> --target windows-x86_64 [--debug|-g|--backtrace] [--no-entry] [--verify-ir] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--extra-tli <file>...] [--cfg <name>...] [--prefix-cache-stats] [--profile-allocations]

Summary:
    Generate assembly, an IR summary, a deterministic textual IR dump, or a metadata-only .tli bundle.

Options:
    -o <file>                      Output assembly, IR, or .tli file
    --message-format <human|json|json-telemetry>  Write NDJSON events to stdout in JSON modes
    --batch <file>                 Read input|output pairs and compile them in one process
    --windows-coff-plan <file>     Read input|object|assembly[|force-assembly] rows and write source|kind|path|reason|archive results
    --prefix-cache-stats           Print typecheck prefix-cache stats for a batch
    --emit-ir                      Emit intermediate representation
    --emit-tli                     Emit a metadata-only .tli interface bundle
    --dump-ir [after-<pass>]       Emit textual IR, optionally after a pass
    --verify-ir                    Verify optimized IR before writing output
    --trace-passes                 Trace optimizer pass/function sizes to stderr
    --pic                          Emit runtime-free no-entry PIC assembly and <output>.fixups
    --no-entry                     Emit library assembly with no program entry (for code without main)
    --target <target>              linux-x86_64 or windows-x86_64
    --backend-mode <mode>          scalar, sse2, avx2, or avx512
    --opt-level <0|1|2|s>|-Os            Select optimizer level
    --debug, -g                    Emit source line and unwind debug information
    --backtrace                    Alias for --debug (includes fatal-backtrace metadata)
    --profile-allocations          Report compiler arena ownership by phase
    --stdlib-root <dir>            Search root for stdlib/... imports
    --extra-tli <file>             Preload a metadata-only .tli bundle for non-stdlib imports (repeatable)
    --cfg <name>                   Enable a compile-time cfg predicate name
")

(define (cli-inspect-help-text)
  (:cold) : String
  (inspect_cli_core.tlci-inspect-help-text))

(define (cli-assemble-help-text)
  (:cold) : String
  "Usage:
    typelisp assemble <file.s> -o <file.o> [--target linux-x86_64|windows-x86_64]

Summary:
    Assemble final TypeLisp x86-64 assembly into a relocatable ELF or COFF object.
")

(define (cli-assemble [count : i64])
  (:cold) : i64
  (if (and
    (or
      (= count 5)
      (and
        (= count 7)
        (cli-eq? (cli-arg 5) "--target")
        (or
          (cli-eq? (cli-arg 6) "linux-x86_64")
          (cli-eq? (cli-arg 6) "windows-x86_64"))))
    (cli-eq? (cli-arg 3) "-o"))
    (match (build_run_core.source-tool-assemble
      (if (and (= count 7) (cli-eq? (cli-arg 6) "windows-x86_64"))
        (Windows)
        (Linux))
      (cli-arg 2)
      (cli-arg 4))
      [(Ok) 0]
      [(Err message)
        (cli-err (& message))
        1])
    (let
      [usage : String (cli-assemble-help-text)]
      (cli-err (& usage))
      1)))

(define (cli-expand-help-text)
  (:cold) : String
  "Usage:
    typelisp expand <file.tl> --at <line>:<column> [--max-bytes <n>] [--target <target>] [--cfg <name>...] [--stdlib-root <dir>...]

Summary:
    Check a source file and show the checked expansion of the innermost macro
    invocation that covers a position, with every enclosing invocation from
    the outermost inward. The expansion is the production expansion the check
    used; inspecting it never builds or runs code.

Options:
    --at <line>:<column>           1-based position inside the invocation
    --max-bytes <n>                Truncate the rendered expansion (default 65536)
    --target <target>              linux-x86_64 or windows-x86_64
    --cfg <name>                   Enable a compile-time cfg predicate name
    --backend-mode <mode>          Validate scalar, sse2, avx2, or avx512; no code is emitted
    --opt-level <0|1|2|s>|-Os            Validate optimizer selection; no code is emitted
    --debug, -g, --backtrace        Accept debug selection; no code is emitted
    --stdlib-root <dir>            Search root for stdlib/... imports
")

(define (cli-explain-help-text)
  (:cold) : String
  ;; The help-surface gate scans this dispatcher block while the rendered help
  ;; is deliberately owned by explain_cli_core. Keep its delegated public
  ;; options visible here as well: --list and --search.
  (explain_cli_core.diagnostic-explain-help-text))

(define (cli-repl-help-text)
  (:cold) : String
  "Usage:
    typelisp repl

Summary:
    Start the TypeLisp REPL.

REPL Commands:
    .help                          Show REPL command help
    .type <expr>                   Print the inferred type without running code
    .load <file>                   Load declarations from a source file
    .exit                          Exit the REPL
")

(define (cli-lsp-help-text)
  (:cold) : String
  "Usage:
    typelisp lsp [--stdlib-root <dir>...] [--prefix-cache-stats]
    typelisp lsp --transcript-batch <manifest> [--stdlib-root <dir>...] [--prefix-cache-stats]

Summary:
    Start the stdio LSP diagnostics server.

Options:
    --stdlib-root <dir>            Search root for stdlib/... imports
    --prefix-cache-stats           Print typecheck prefix-cache stats on stderr when the server exits
    --transcript-batch <file>      Run file-bounded transcript sessions serially (test tooling)

Initialization options:
    target                         linux-x86_64 or windows-x86_64 (default: server host)
    cfg                            Array of compile-time cfg predicate names
    Fields may be direct or nested under initializationOptions.typelisp.
")

(define (cli-new-help-text)
  (:cold) : String
  "Usage:
    typelisp new [--lib] <name>

Summary:
    Scaffold a new package directory.

Options:
    --lib                          Scaffold a static library package
    --message-format <human|json>  Write versioned NDJSON events to stdout in json mode
")

(define (cli-init-help-text)
  (:cold) : String
  "Usage:
    typelisp init [--lib] <name>

Summary:
    Scaffold a package in the current directory.

Options:
    --lib                          Scaffold a static library package
    --message-format <human|json>  Write versioned NDJSON events to stdout in json mode
")

(define (cli-help-flag? [value : (& str)])
  (:cold) : bool
  (or (cli-eq? value "--help") (cli-eq? value "-h")))

(define (cli-subcommand-help-request? [count : i64])
  (:cold) : bool
  (and (= count 3) (cli-help-flag? (& (cli_option.cli-argv 2)))))

(define (cli-print-help-text [text : String] [code : i64])
  (:cold) : i64
  (if (events.machine?)
    (events.write-progress (& text))
    (cli-err text))
  code)

(define (cli-print-help [code : i64])
  (:cold) : i64
  (cli-print-help-text (cli-help-text) code))

(define (cli-print-version)
  (:cold) : i64
  (io.print-format
    "{}"
    (cli-cat
      "typelisp "
      (cli-cat
        (build_identity.compiler-build-git-hash-shared-view)
        (cli-cat " built " (cli-cat cli-build-date "\n")))))
  0)

(define (cli-print-producer-identity)
  (:cold) : i64
  (io.print-format
    "{}"
    (cli-cat (build_identity.compiler-build-producer-identity) "\n"))
  0)

(define (cli-cache-help-request? [count : i64]) : bool
  (or
    (cli-subcommand-help-request? count)
    (and
      (= count 4)
      (cache_cli.cache-command? (& (cli_option.cli-argv 2)))
      (cli-help-flag? (& (cli_option.cli-argv 3))))))

(define (cli-dispatch [command : String] [count : i64])
  (:cold) : i64
  (cond
    [(or
        (cli-eq? command "help")
        (cli-eq? command "--help")
        (cli-eq? command "-h"))
      (cli-print-help 0)]
    [(cli-eq? command "--version") (cli-print-version)]
    [(cli-eq? command "--producer-identity") (cli-print-producer-identity)]
    [(cli-eq? command "assemble")
      (if (cli-subcommand-help-request? count)
        (cli-print-help-text (cli-assemble-help-text) 0)
        (cli-assemble count))]
    [(cli-eq? command "build")
      (if (cli-subcommand-help-request? count)
        (cli-print-help-text (cli-build-help-text) 0)
        (build_cli_core.build-run-from
          2
          count
          (build_identity.compiler-build-producer-identity)))]
    [(cli-eq? command "cache")
      (if (cli-cache-help-request? count)
        (cli-print-help-text (cli-cache-help-text) 0)
        (cache_cli.cache-run-from 2 count))]
    [(cli-eq? command "config")
      (if (or
        (cli-subcommand-help-request? count)
        (and
          (= count 4)
          (cli-eq? (cli-arg 2) "show")
          (cli-help-flag? (& (cli-arg 3)))))
        (cli-print-help-text (cli-config-help-text) 0)
        (config_cli_core.config-run-from 2 count))]
    [(cli-eq? command "clean")
      (if (cli-subcommand-help-request? count)
        (cli-print-help-text (cli-clean-help-text) 0)
        (clean_cli_core.clean-run-from 2 count))]
    [(cli-eq? command "run")
      (if (cli-subcommand-help-request? count)
        (cli-print-help-text (cli-run-help-text) 0)
        (run_cli_core.run-run-from
          2
          count
          (build_identity.compiler-build-producer-identity)))]
    [(cli-eq? command "check")
      (if (cli-subcommand-help-request? count)
        (cli-print-help-text (cli-check-help-text) 0)
        (check_cli_core.selfhost-check-run-from 2 count))]
    [(cli-eq? command "fmt")
      (if (cli-subcommand-help-request? count)
        (cli-print-help-text (cli-fmt-help-text) 0)
        (format_cli_core.fmt-run-from 2 count))]
    [(cli-eq? command "lint")
      (if (cli-subcommand-help-request? count)
        (cli-print-help-text (cli-lint-help-text) 0)
        (lint_driver_core.selfhost-lint-run-from 2 count))]
    [(cli-eq? command "test")
      (if (cli-subcommand-help-request? count)
        (cli-print-help-text (cli-test-help-text) 0)
        (test_cli_core.tltest-run-from 2 count))]
    [(cli-eq? command "doc")
      (if (cli-subcommand-help-request? count)
        (cli-print-help-text (cli-doc-help-text) 0)
        (doc_cli_core.doc-run-from 2 count))]
    [(cli-eq? command "compile")
      (if (cli-subcommand-help-request? count)
        (cli-print-help-text (cli-compile-help-text) 0)
        (compile_cli_core.compile-cli-run count))]
    [(cli-eq? command "expand")
      (if (cli-subcommand-help-request? count)
        (cli-print-help-text (cli-expand-help-text) 0)
        (expand_cli_core.selfhost-expand-run-from 2 count))]
    [(cli-eq? command "explain")
      (if (cli-subcommand-help-request? count)
        (cli-print-help-text (cli-explain-help-text) 0)
        (explain_cli_core.diagnostic-explain-run-from 2 count))]
    [(cli-eq? command "inspect")
      (if (cli-subcommand-help-request? count)
        (cli-print-help-text (cli-inspect-help-text) 0)
        (inspect_cli_core.tlci-inspect-run-from 2 count))]
    [(cli-eq? command "lsp")
      (if (cli-subcommand-help-request? count)
        (cli-print-help-text (cli-lsp-help-text) 0)
        (lsp_frame_core.lsp-frame-run-from 2 count))]
    [(cli-eq? command "repl")
      (if (cli-subcommand-help-request? count)
        (cli-print-help-text (cli-repl-help-text) 0)
        (repl_cli_core.repl-run-from 2 count))]
    [(cli-eq? command "new")
      (if (cli-subcommand-help-request? count)
        (cli-print-help-text (cli-new-help-text) 0)
        (scaffold_cli_core.scaffold-new-run-from 2 count))]
    [(cli-eq? command "init")
      (if (cli-subcommand-help-request? count)
        (cli-print-help-text (cli-init-help-text) 0)
        (scaffold_cli_core.scaffold-init-run-from 2 count))]
    [else
      (cli-err (cli-cat "typelisp: unknown subcommand " command))
      (cli-err "\n\n")
      (cli-print-help 1)]))

(define (cli-message-arguments [command : (& str)] [count : i64]) : bool
  (cond
    [(cli-eq? command "cache")
      (cli_option.cli-message-arguments!
        cache_cli.cache-cli-options
        2
        count
        false)]
    [(cli-eq? command "compile")
      (cli_option.cli-message-arguments!
        compile_cli_core.compile-message-cli-options
        2
        count
        true)]
    [(cli-eq? command "build")
      (cli_option.cli-message-arguments!
        build_cli_core.build-message-cli-options
        2
        count
        true)]
    [(cli-eq? command "clean")
      (cli_option.cli-message-arguments!
        clean_cli_core.clean-cli-options
        2
        count
        false)]
    [(or (cli-eq? command "new") (cli-eq? command "init"))
      (cli_option.cli-message-arguments!
        scaffold_cli_core.scaffold-cli-options
        2
        count
        false)]
    [(cli-eq? command "check")
      (cli_option.cli-message-arguments!
        check_cli_core.check-cli-options
        2
        count
        true)]
    [(cli-eq? command "lint")
      (cli_option.cli-message-arguments!
        lint_driver_core.lint-cli-options
        2
        count
        false)]
    [(cli-eq? command "doc") (doc_cli_core.doc-message-arguments! count)]
    [(cli-eq? command "run") (run_cli_core.run-cli-message-arguments! 2 count)]
    [else true]))

(define (cli-run-command [command : String] [count : i64]) : i64
  (if (or
    (cli-subcommand-help-request? count)
    (and (cli-eq? command "cache") (cli-cache-help-request? count))
    (cli-help-flag? (& command))
    (cli-eq? command "help")
    (cli-eq? command "--version")
    (cli-eq? command "--producer-identity")
    (and
      (cli-eq? command "config")
      (= count 4)
      (cli-eq? (cli-arg 2) "show")
      (cli-help-flag? (& (cli-arg 3))))
    (and
      (= count 4)
      (cli-eq? command "build")
      (let
        [mode : String (cli_option.cli-argv 2)]
        (or
          (cli-eq? mode "--package-worker")
          (cli-eq? mode "--package-doctest-worker")
          (cli-eq? mode "--package-deps-worker"))))
    (= (user_config.user-config-initialize!) 0))
    (cli-dispatch command count)
    1))

(define (main) : i64
  (cfg compiler-arena-sanitizer (cli-arena-sanitize-enable) unit)
  (cfg
    compile-startup-profile
    (startup_profile.compiler-startup-profile-mark-main-entry!)
    unit)
  (if (< (cli-argc) 2)
    (cli-print-help 1)
    (let
      [command : String (cli-arg 1)]
      [status : i64
        (if (cli-message-arguments (& command) (cli-argc))
          (cli-run-command
            (string.copy (& command))
            (cli_option.cli-argv-count))
          1)]
      (if (events.machine?)
        (events.finish-command (& command) status)
        status))))