;; Public command catalog. Each option row has a usage field, a tab, and
;; its aligned description. Discovery reads spellings and values only from
;; the usage field. Help and reference render the same rows.
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)

(defstruct CommandPage
  (name String)
  (summary String)
  (choices String)
  (intro String)
  (options String)
  (footer String))

(define (root-help) : String
  (str_cat.str-cat
    "Synopsis:
    typelisp - A typed Lisp/Scheme dialect with x86_64 backend

Usage:
    typelisp <command> [options]
    typelisp <command> --help

Commands:
"
    (command-listing)
    "
Global Options:
    --help, -h                     Show root or command help
    --version                      Show the compiler build git hash and date

Common Command Options:
    --message-format <human|json>  Machine events for build, check, compile,
                                   doc, explain, lint, run, test, new, init, clean,
                                   cache, expand, and inspect
    --message-format json-telemetry  Include compiler timings and cache data for build, check, and compile
    --target <target>              linux-x86_64 or windows-x86_64
    --backend-mode <mode>          scalar, sse2, avx2, or avx512
    --manifest-path <file>         Package manifest path
    --stdlib-root <dir>            Search root for stdlib/... imports
    --max-errors <n>               Errors reported per compiled root before
                                   stopping (1 to 1000000; default 50)
    --opt-level <0|1|2|s>|-Os            Select optimizer level
    --debug, -g                    Emit source line and unwind debug information
    --backtrace                    Alias for --debug (includes fatal-backtrace metadata)
    --cfg <name>                   Enable a compile-time cfg predicate name

Environment:
    TYPELISP_STDLIB_ROOT           Optional fallback root before embedded stdlib
    TYPELISP_BACKTRACE             off, short, or full for backtrace-enabled binaries
    TYPELISP_REMAP_PATH_PREFIX     FROM=TO mapping for debug and fatal-site paths

Run `typelisp <command> --help` for command-specific usage.
"))

(define (cli-assemble-page) : CommandPage
  (CommandPage
    "assemble"
    "Assemble compiler output into an ELF or COFF object"
    ""
    "Usage:
    typelisp assemble <file.s> -o <file.o> [--target linux-x86_64|windows-x86_64]

Summary:
    Assemble final TypeLisp x86-64 assembly into a relocatable ELF or COFF object.
"
    "    -o <file.o>\t                    Object output path
    --target <target>\t              Object target
"
    ""))

(define (cli-build-page) : CommandPage
  (CommandPage
    "build"
    "Build a source file or package artifact"
    ""
    "Usage:
    typelisp build <file.tl> [-o <exe>] [--debug|-g|--backtrace] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>] [--cfg <name>...]
    typelisp build [--deps-only] [--manifest-path <typelisp.pkg>] [--debug|-g|--backtrace] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>] [--cfg <name>...]

Summary:
    Build a source file or package artifact.
    A cross build uses stdlib source when automatic discovery finds no target
    install. Closed builds, including --debug builds, can use the built-in PE
    and ELF linkers.
"
    "    --message-format <human|json|json-telemetry>\t  Write NDJSON events to stdout in JSON modes
    -o <exe>\t                       Source build executable output path
    --deps-only\t                    Build package dependencies without building the root package
    --manifest-path <file>\t         Defaults to nearest typelisp.pkg upward
    --profile dev|release\t          Package build profile (default dev)
    --release\t                      Alias for --profile release
    --target <target>\t              linux-x86_64 or windows-x86_64
    --backend-mode <mode>\t          scalar, sse2, avx2, or avx512
    --opt-level <0|1|2|s>|-Os\t            Optimizer level (source default 1; package release 2, dev 0)
    --debug, -g\t                    Emit line tables and linker debug information
    --backtrace\t                    Alias for --debug (includes fatal-backtrace metadata)
    --locked\t                       Require the complete typelisp.lock; never rewrite it
    --offline\t                      Run no remote Git operation; use lock pins and cached sources
    --frozen\t                       --locked and --offline, and leave the package cache unchanged
    --update-lock\t                  Refresh remote pins and rewrite typelisp.lock
    --link-lib <name>\t              Link a named native library for source builds
    --link-search <dir>\t            Add a native linker library search directory
    --link-arg <arg>\t               Pass a raw native linker argument
    --link-explain <file>\t          Write why the internal linker kept or dropped each input
    --cfg <name>\t                   Enable a repeatable compile-time cfg predicate name
    --max-errors <n>\t               Errors reported per compiled root before stopping (1 to 1000000; default 50)
    --stdlib-root <dir>\t            Search root for stdlib/... imports
    --sysroot <dir>\t                Require the selected target bundle in this sysroot
    --no-prebuilt-stdlib\t           Skip prebuilt stdlib discovery
"
    ""))

(define (cli-cache-page) : CommandPage
  (CommandPage
    "cache"
    "Inspect and prune the package cache"
    "location status verify prune restore purge"
    "Usage:
    typelisp cache location [options]
    typelisp cache status [options]
    typelisp cache verify [options]
    typelisp cache prune [--apply] [options]
    typelisp cache restore <token> [options]
    typelisp cache purge <token> [options]

Commands:
    location  Show the effective package cache root
    status    Observe lock references, cache metadata, sizes and orphan entries
    verify    Verify the checkout of every locked cache reference
    prune     List entries no lock row references; quarantine them with --apply
    restore   Return a quarantined entry to its empty slot
    purge     Delete one quarantined entry
"
    "    --manifest-path <path>\t        Select a package manifest
    --apply\t                       Quarantine the prune candidates (prune only)
    --message-format <human|json>\t Write schema-1 NDJSON with json
"
    "
Location, status, verify and prune without --apply are read-only.
Status observes metadata without verifying source integrity.
Verify exits nonzero if any locked checkout fails verification.
Prune skips entries that a running build or worker is using.
"))

(define (cli-check-page) : CommandPage
  (CommandPage
    "check"
    "Type check a source file or package"
    ""
    "Usage:
    typelisp check [<file.tl>] [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--target <target>] [--cfg <name>...] [--stdlib-root <dir>...] [--max-errors <n>]
    typelisp check --batch <inputs.txt> [--target <target>] [--cfg <name>...] [--stdlib-root <dir>...] [--max-errors <n>]

Summary:
    Type check a source file or package.
"
    "    --message-format <human|json|json-telemetry>\t  Write NDJSON events to stdout in JSON modes
    --manifest-path <file>\t         Defaults to nearest typelisp.pkg upward
    --profile dev|release\t          Package dependency profile (default dev)
    --release\t                      Alias for --profile release
    --locked\t                       Require the complete typelisp.lock; never rewrite it
    --offline\t                      Run no remote Git operation; use lock pins and cached sources
    --frozen\t                       --locked and --offline, and leave the package cache unchanged
    --update-lock\t                  Refresh remote pins and rewrite typelisp.lock
    --batch <file>\t                 Read newline-separated input paths and emit framed per-entry results
    --target <target>\t              linux-x86_64 or windows-x86_64
    --cfg <name>\t                   Enable a compile-time cfg predicate name
    --backend-mode <mode>\t          Validate scalar, sse2, avx2, or avx512; no code is emitted
    --opt-level <0|1|2|s>|-Os\t            Validate optimizer selection; no code is emitted
    --debug, -g, --backtrace\t        Accept debug selection; no code is emitted
    --max-errors <n>\t               Errors reported per compiled root before stopping (1 to 1000000; default 50)
    --stdlib-root <dir>\t            Search root for stdlib/... imports
    --sysroot <dir>\t                Select a prebuilt stdlib sysroot
    --no-prebuilt-stdlib\t           Skip prebuilt stdlib discovery
"
    ""))

(define (cli-clean-page) : CommandPage
  (CommandPage
    "clean"
    "Remove build artifacts"
    ""
    "Usage:
    typelisp clean [<file.tl>] [--manifest-path <typelisp.pkg>] [--dry-run]
    typelisp clean --experiments [--manifest-path <typelisp.pkg>] [--dry-run]

Summary:
    Remove source, package, or dedicated ad-hoc experiment artifacts.
"
    "    --dry-run\t                      List artifacts without deleting them
    --experiments\t                  Remove only target/exp at the package root
    --manifest-path <file>\t         Defaults to nearest typelisp.pkg upward
    --message-format <human|json>\t  Write versioned NDJSON events to stdout in json mode
"
    ""))

(define (cli-config-page) : CommandPage
  (CommandPage
    "config"
    "Show effective build configuration"
    "show"
    "Usage:
    typelisp config show [<file.tl> | --manifest-path <typelisp.pkg>] [options]

Summary:
    Explain what build would use. Without a source file, discover the nearest
    typelisp.pkg from the current directory.
"
    "    --lint\t                          Explain resolved lint policy and baseline
    --baseline <file>\t              Explain a baseline check override with --lint
    --generate-baseline <file>\t     Explain a baseline generation override with --lint
    --baseline-ratchet <report|stale>\t  Explain a baseline ratchet override with --lint
    --check\t                         Enable legacy enforcement with --lint
    --name-case\t                     Enable name-case warnings with --lint
    --redundant-begin\t               Enable redundant-begin warnings with --lint
    --manual-result-propagation\t     Enable manual-result-propagation warnings with --lint
    --redundant-function-name\t       Enable redundant-function-name warnings with --lint
    --deprecated-string-concat\t      Enable string-concat warnings with --lint
    --format <human|json>\t          Output format (default human)
    --verbose\t                     Include shadowed assignments
    --manifest-path <file>\t        Select a package manifest
    --profile <dev|release>\t       Select the package build profile
    --release\t                     Alias for --profile release
    --target <target>\t             Select the build target
    --backend-mode <mode>\t         Select the backend
    --opt-level <0|1|2|s>, -Os\t     Select optimization
    --debug, -g, --backtrace\t       Enable debug info
    --cfg <name>\t                   Enable a compile-time cfg
    --stdlib-root <dir>\t            Add a stdlib search root
    --sysroot <dir>\t                Select a prebuilt stdlib sysroot
    --no-prebuilt-stdlib\t           Disable prebuilt stdlib lookup
    --locked, --offline\t            Select the package policy
    --frozen, --update-lock\t        Select the package policy
    --deps-only\t                    Explain a dependency-only package build
    -o <exe>\t                       Select the source build output path
    --link-lib <name>\t              Link a named native library for source builds
    --link-search <dir>\t            Add a source linker search path
    --link-arg <arg>\t               Pass a raw source linker argument
"
    ""))

(define (cli-compile-page) : CommandPage
  (CommandPage
    "compile"
    "Generate assembly or IR"
    ""
    "Usage:
    typelisp compile <file.tl> [-o <file>] [--debug|-g|--backtrace] [--emit-ir | --dump-ir [after-<pass>] | --emit-tli] [--verify-ir] [--trace-passes] [--pic | --no-entry] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>] [--extra-tli <file>...] [--cfg <name>...] [--profile-allocations]
    typelisp compile --batch <input-output-list> [--debug|-g|--backtrace] [--no-entry] [--verify-ir] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>] [--extra-tli <file>...] [--cfg <name>...] [--prefix-cache-stats] [--profile-allocations]
    typelisp compile --batch <artifact-list> --windows-coff-plan <result-plan> --target windows-x86_64 [--debug|-g|--backtrace] [--no-entry] [--verify-ir] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>] [--extra-tli <file>...] [--cfg <name>...] [--prefix-cache-stats] [--profile-allocations]

Summary:
    Generate assembly, an IR summary, a deterministic textual IR dump, or a metadata-only .tli bundle.
    Each output is written beside its destination and renamed over it, so a failed compile leaves an
    existing output's bytes unchanged. The output's directory must therefore be writable even when
    the output file is; a symlink output is replaced by a regular file instead of written through;
    and a replaced output takes a newly created file's permissions.
"
    "    -o <file>\t                      Output assembly, IR, or .tli file
    --message-format <human|json|json-telemetry>\t  Write NDJSON events to stdout in JSON modes
    --batch <file>\t                 Read input|output pairs and compile them in one process
    --windows-coff-plan <file>\t     Read input|object|assembly[|force-assembly] rows and write source|kind|path|reason|archive results
    --prefix-cache-stats\t           Print typecheck prefix-cache stats for a batch
    --emit-ir\t                      Emit intermediate representation
    --emit-tli\t                     Emit a metadata-only .tli interface bundle
    --dump-ir [after-<pass>]\t       Emit textual IR, optionally after a pass
    --verify-ir\t                    Verify optimized IR before writing output
    --trace-passes\t                 Trace optimizer pass/function sizes to stderr
    --pic\t                          Emit runtime-free no-entry PIC assembly and <output>.fixups
    --no-entry\t                     Emit library assembly with no program entry (for code without main)
    --target <target>\t              linux-x86_64 or windows-x86_64
    --backend-mode <mode>\t          scalar, sse2, avx2, or avx512
    --opt-level <0|1|2|s>|-Os\t            Select optimizer level
    --debug, -g\t                    Emit source line and unwind debug information
    --backtrace\t                    Alias for --debug (includes fatal-backtrace metadata)
    --profile-allocations\t          Report compiler arena ownership by phase
    --max-errors <n>\t               Errors reported per compiled root before stopping (1 to 1000000; default 50)
    --stdlib-root <dir>\t            Search root for stdlib/... imports
    --extra-tli <file>\t             Preload a metadata-only .tli bundle for non-stdlib imports (repeatable)
    --cfg <name>\t                   Enable a compile-time cfg predicate name
    --sysroot <dir>\t                Select a prebuilt stdlib sysroot
    --no-prebuilt-stdlib\t           Skip prebuilt stdlib discovery
"
    ""))

(define (cli-doc-page) : CommandPage
  (CommandPage
    "doc"
    "Generate documentation or run doc tests"
    ""
    "Usage:
    typelisp doc <file.tl> [<out.md>|-o <out.md>] [--stdlib-root <dir>...] [--max-errors <n>]
    typelisp doc [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--open] [--no-deps]
    typelisp doc -o <out.md> [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--stdlib-root <dir>...] [--max-errors <n>]
    typelisp doc --test [<file.tl>...] [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--stdlib-root <dir>...] [--max-errors <n>]
    typelisp doc --test --batch <inputs.txt> [--stdlib-root <dir>...] [--max-errors <n>] [--prefix-cache-stats]
    typelisp doc --html <file.tl> [<imported.tl>...] <out.html>
    typelisp doc --load <file.tl> <out.md> [--stdlib-root <dir>...]

Summary:
    Generate documentation or check TypeLisp fenced examples.
"
    "    --html\t                         Generate HTML from the listed inputs
    --load\t                         Generate Markdown with imported sources
    -o <out.md>\t                    Preserve single-file Markdown output; omit for target/doc/index.html
    --open\t                         Open the generated local HTML index when a graphical session is available
    --no-deps\t                      Generate documentation for the root package only
    --test\t                         Check TypeLisp fenced examples in docs
    --batch <file>\t                 Read newline-separated doc-test input paths
    --prefix-cache-stats\t           Print typecheck prefix-cache stats for a batch
    --manifest-path <file>\t         Defaults to nearest typelisp.pkg upward for package docs
    --profile dev|release\t          Dependency profile for package doctests (default dev)
    --release\t                      Alias for --profile release
    --locked\t                       Require the complete typelisp.lock; never rewrite it
    --offline\t                      Run no remote Git operation; use lock pins and cached sources
    --frozen\t                       --locked and --offline, and leave the package cache unchanged
    --update-lock\t                  Refresh remote pins and rewrite typelisp.lock
    --max-errors <n>\t               Errors reported per compiled root before stopping (1 to 1000000; default 50)
    --stdlib-root <dir>\t            Search root for stdlib/... imports
    --message-format <human|json>\t  Write versioned NDJSON events to stdout in json mode
"
    "
Output:
    Package docs default to the offline HTML site target/doc/index.html beside the manifest.
    Explicit -o remains deterministic single-file Markdown output and cannot be combined with --open.
"))

(define (cli-expand-page) : CommandPage
  (CommandPage
    "expand"
    "Show the checked expansion of a macro invocation"
    ""
    "Usage:
    typelisp expand <file.tl> [--at <line>:<column>] [--generated-declarations] [--types] [--max-bytes <n>] [--max-depth <n>] [--target <target>] [--cfg <name>...] [--stdlib-root <dir>...]
    typelisp expand [<file.tl>] --manifest-path <typelisp.pkg> [--dependency-macros-from-source] [--at <line>:<column>] [--generated-declarations] [--types] [--max-bytes <n>] [--max-depth <n>]

Summary:
    Check a source file and show the checked expansion of the innermost macro
    invocation that covers a position, with every enclosing invocation from
    the outermost inward. Without --at, list every invocation of the file.
    With --manifest-path, check the package as `typelisp check` does, its
    dependencies built, and inspect one of its sources, the entry by default.
    The expansion is the production expansion the check used; inspecting it
    never builds the inspected source or runs code. Each invocation reports the route that ran its
    transformer, native TLCI code, source CTFE, or unknown once more native
    invocations ran than the route journal holds; the route never changes the
    expansion. Generated declarations list the invocations nested inside them.
    --dependency-macros-from-source loads the package's dependencies from
    source, so their macros run in source CTFE; comparing the two reports
    checks the native TLCI route against source CTFE.
"
    "    --message-format <human|json>\t  Write versioned macro records to stdout in json mode
    --at <line>:<column>\t           1-based position inside the invocation
    --max-bytes <n>\t                Truncate the rendered expansion (default 65536)
    --max-depth <n>\t                Elide forms and skip invocations nested deeper (default 256)
    --generated-declarations\t       List the declarations invocations generated
    --types\t                        List generated declarations with their resolved types
    --manifest-path <file>\t         Inspect a source of this package, the entry by default
    --dependency-macros-from-source\t Run the dependencies' macros in source CTFE
    --target <target>\t              linux-x86_64 or windows-x86_64
    --cfg <name>\t                   Enable a compile-time cfg predicate name
    --backend-mode <mode>\t          Validate scalar, sse2, avx2, or avx512; no code is emitted
    --opt-level <0|1|2|s>|-Os\t            Validate optimizer selection; no code is emitted
    --debug, -g, --backtrace\t        Accept debug selection; no code is emitted
    --stdlib-root <dir>\t            Search root for stdlib/... imports
"
    ""))

(define (cli-explain-page) : CommandPage
  (CommandPage
    "explain"
    "Explain a diagnostic code"
    ""
    "Usage:
    typelisp explain <code> [--message-format <human|json>]
    typelisp explain --list [--message-format <human|json>]
    typelisp explain --search <term> [--message-format <human|json>]

Summary:
    Explain, list, or search TypeLisp diagnostic codes. Code lookup is
    ASCII case-insensitive.
"
    "    --list\t                         List diagnostic codes
    --search <term>\t                Search diagnostic explanations
    --message-format <human|json>\t Write schema-1 NDJSON with json
"
    ""))

(define (cli-fetch-page) : CommandPage
  (CommandPage
    "fetch"
    "Fetch package dependency sources without compiling"
    ""
    "Usage:
    typelisp fetch [--manifest-path <typelisp.pkg>] [--target <target>] [--dependency-context normal|test] [--locked|--offline|--frozen|--update-lock]

Summary:
    Resolve the package's active remote dependencies for one target and
    dependency context (default test, which includes normal), publish verified
    exact sources to the package cache, and maintain typelisp.lock as the
    policy permits. Nothing is compiled, linked, or run.
"
    "    --manifest-path <file>\t         Defaults to nearest typelisp.pkg upward
    --target <target>\t              linux-x86_64 or windows-x86_64 (default host)
    --dependency-context <normal|test>\t  Dependency context (default test)
    --locked\t                       Require the complete typelisp.lock; never rewrite it
    --offline\t                      Run no remote Git operation; use lock pins and cached sources
    --frozen\t                       --locked and --offline, and leave the package cache unchanged
    --update-lock\t                  Refresh remote pins and rewrite typelisp.lock
"
    ""))

(define (cli-fmt-page) : CommandPage
  (CommandPage
    "fmt"
    "Format source files or a package"
    ""
    "Usage:
    typelisp fmt [<file.tl>...] [--check] [--manifest-path <typelisp.pkg>] [--target <target>] [--cfg <name>...] [--stdlib-root <dir>...]

Summary:
    Format source files or every source in a package.
"
    "    --check\t                        Report files that would change without writing them
    --manifest-path <file>\t         Defaults to nearest typelisp.pkg upward
    --target <target>\t              Validate target; formatting retains all target branches
    --cfg <name>\t                   Accept cfg selection; every CST branch remains formatted
    --stdlib-root <dir>\t            Accepted but unused; formatting does not load imports
"
    ""))

(define (cli-header-page) : CommandPage
  (CommandPage
    "header"
    "Render the C header of a source file's C exports"
    ""
    "Usage:
    typelisp header <file.tl> --export <name>... [--out <file>] [--emit-abi] [--target <target>] [--cfg <name>...] [--stdlib-root <dir>...]

Summary:
    Check a source file and print the deterministic C header for the named
    C exports: functions carrying (:export-symbol \"<name>\") that --export
    names. Rendering never assembles, links or needs a C compiler.
"
    "    --export <name>\t                Export the function with this :export-symbol name (repeatable)
    --out <file>\t                   Write the header to a file instead of stdout
    --emit-abi\t                     Print the canonical C ABI table instead of the header
    --target <target>\t              linux-x86_64 or windows-x86_64
    --cfg <name>\t                   Enable a compile-time cfg predicate name
    --backend-mode <mode>\t          Validate scalar, sse2, avx2, or avx512; no code is emitted
    --opt-level <0|1|2|s>|-Os\t            Validate optimizer selection; no code is emitted
    --debug, -g, --backtrace\t        Accept debug selection; no code is emitted
    --stdlib-root <dir>\t            Search root for stdlib/... imports
"
    ""))

(define (scaffold-option-rows) : String
  "    --lib\t                           Scaffold a static library (default binary)
    --layout <src|flat>\t             Place source under src/ (default) or in the package root
    --readme\t                        Include a README
    --license 0BSD\t                  Include the Zero-Clause BSD license
    --ci github\t                     Include Linux and Windows GitHub Actions checks
    --no-tests\t                      Omit the sample inline test
    --lint-policy\t                   Set the project redundant-begin rule to deny
    --dry-run\t                       Preview the planned files without writing them
    --message-format <human|json>\t   Write versioned NDJSON events in json mode
")

(define (cli-init-page) : CommandPage
  (CommandPage
    "init"
    "Scaffold a package in the current directory"
    ""
    "Usage:
    typelisp init [options] (<name> | --name <name>)

Summary:
    Scaffold a package in the current directory.
"
    (str_cat.str-cat
      "    --name <name>\t                   Supply the package name instead of a positional name
    --resume\t                        Resume an interrupted scaffold with matching files
"
      (scaffold-option-rows))
    ""))

(define (cli-inspect-page) : CommandPage
  (CommandPage
    "inspect"
    "Inspect a TypeLisp comptime image"
    "sysroot embedded:stdlib.tlci"
    "Usage:
    typelisp inspect <file.tli|file.tlci|embedded:stdlib.tlci>
    typelisp inspect sysroot [--sysroot <dir>] [--no-prebuilt-stdlib] [--target <target>]

Summary:
    Inspect a TypeLisp module interface or comptime image.
"
    "    --message-format <human|json>\t  Write a versioned tlci-image record to stdout in json mode
    --sysroot <dir>\t                Select a prebuilt stdlib sysroot
    --no-prebuilt-stdlib\t           Skip prebuilt stdlib discovery
    --target <target>\t              Select the target sysroot
"
    ""))

(define (cli-lint-page) : CommandPage
  (CommandPage
    "lint"
    "Lint source files or a package"
    ""
    "Usage:
    typelisp lint [<file.tl>...] [--check | --baseline <file> | --generate-baseline <file>] [--format <rich|flat>] [--deprecated-string-concat] [--redundant-function-name] [--redundant-begin] [--manual-result-propagation] [--prefer-dotted-field] [--name-case] [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--target <target>] [--cfg <name>...] [--stdlib-root <dir>...] [--max-errors <n>] [--extra-tli <file>...] [--baseline-ratchet <report|stale>] [--baseline-root <dir>] [--baseline-package <name>] [--baseline-generated <path>...] [--fix | --fix-dry-run] [--fix-include-maybe-incorrect]

Summary:
    Lint source files or every source in a package.
"
    "    --message-format <human|json>\t  Write versioned NDJSON events to stdout in json mode
    --generate-baseline <file>\t      Write a baseline artifact for this source set
    --baseline <file>\t               Check findings against a baseline artifact
    --baseline-ratchet <report|stale>\t  Report stale entries or fail on them
    --baseline-root <dir>\t           Use this directory as the source path root
    --baseline-package <name>\t       Set the portable package identity
    --baseline-generated <path>\t     Mark a package-relative source as generated (repeatable)
    --check\t                        Exit non-zero for findings (incompatible with an active baseline)
    --fix\t                          Apply the offered fixes, formatted and rechecked, in one transaction
    --fix-dry-run\t                  Print the diff --fix would apply; exit 1 when it would change a file
    --fix-include-maybe-incorrect\t  Also apply fixes marked maybe-incorrect
    --format <rich|flat>\t           Rich source diagnostics (default) or stable line output
    --deprecated-string-concat\t     Enable staged string concat deprecation lint
    --redundant-function-name\t      Enable staged redundant module-prefix lint
    --redundant-begin\t              Enable staged redundant begin lint
    --manual-result-propagation\t    Enable staged manual Result propagation lint (inventory summary on stderr)
    --prefer-dotted-field\t          Deprecated compatibility flag; dotted fields are required
    --name-case\t                    Enable staged declaration/binder casing lints
    --manifest-path <file>\t         Defaults to nearest typelisp.pkg upward
    --profile dev|release\t          Package dependency profile (default dev)
    --release\t                      Alias for --profile release
    --locked\t                       Require the complete typelisp.lock; never rewrite it
    --offline\t                      Run no remote Git operation; use lock pins and cached sources
    --frozen\t                       --locked and --offline, and leave the package cache unchanged
    --update-lock\t                  Refresh remote pins and rewrite typelisp.lock
    --target <target>\t              linux-x86_64 or windows-x86_64
    --cfg <name>\t                   Enable a compile-time cfg predicate name
    --backend-mode <mode>\t          Validate scalar, sse2, avx2, or avx512; no code is emitted
    --opt-level <0|1|2|s>|-Os\t            Validate optimizer selection; no code is emitted
    --debug, -g, --backtrace\t        Accept debug selection; no code is emitted
    --max-errors <n>\t               Errors reported per compiled root before stopping (1 to 1000000; default 50)
    --stdlib-root <dir>\t            Search root for stdlib/... imports
    --extra-tli <file>\t             Load dependency interfaces that match each file's cfg
"
    ""))

(define (cli-lsp-page) : CommandPage
  (CommandPage
    "lsp"
    "Start stdio LSP diagnostics server"
    ""
    "Usage:
    typelisp lsp [--stdlib-root <dir>...] [--prefix-cache-stats]
    typelisp lsp --transcript-batch <manifest> [--stdlib-root <dir>...] [--prefix-cache-stats]

Summary:
    Start the stdio LSP diagnostics server.
"
    "    --stdlib-root <dir>\t            Search root for stdlib/... imports
    --prefix-cache-stats\t           Print typecheck prefix-cache stats on stderr when the server exits
    --transcript-batch <file>\t      Run file-bounded transcript sessions serially (test tooling)
"
    "
Initialization options:
    target                         linux-x86_64 or windows-x86_64 (default: server host)
    cfg                            Array of compile-time cfg predicate names
    Fields may be direct or nested under initializationOptions.typelisp.
"))

(define (cli-new-page) : CommandPage
  (CommandPage
    "new"
    "Scaffold a new package directory"
    ""
    "Usage:
    typelisp new [options] <destination>

Summary:
    Scaffold a new package directory.
"
    (str_cat.str-cat
      "    --name <name>\t                   Override the package name inferred from the destination
"
      (scaffold-option-rows))
    ""))

(define (cli-repl-page) : CommandPage
  (CommandPage
    "repl"
    "Start minimal stdio REPL"
    ""
    "Usage:
    typelisp repl

Summary:
    Start the TypeLisp REPL.

REPL Commands:
    .help                          Show REPL command help
    .type <expr>                   Print the inferred type without running code
    .load <file>                   Load declarations from a source file
    .exit                          Exit the REPL
"
    ""
    ""))

(define (cli-run-page) : CommandPage
  (CommandPage
    "run"
    "Compile, link, and run a source file or package"
    ""
    "Usage:
    typelisp run <file.tl> [--debug|-g|--backtrace] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>] [--cfg <name>...] [-- args...]
    typelisp run [--manifest-path <typelisp.pkg>] [--debug|-g|--backtrace] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>] [--cfg <name>...] [-- args...]

Summary:
    Compile, link, and run a source file or package binary.
"
    "    --message-format <human|json>\t  Write NDJSON to stdout and program output to stderr in json mode
    --manifest-path <file>\t         Defaults to nearest typelisp.pkg upward for package runs
    --profile dev|release\t          Package build profile (default dev)
    --release\t                      Alias for --profile release
    --locked\t                       Require the complete typelisp.lock; never rewrite it
    --offline\t                      Run no remote Git operation; use lock pins and cached sources
    --frozen\t                       --locked and --offline, and leave the package cache unchanged
    --update-lock\t                  Refresh remote pins and rewrite typelisp.lock
    --target <target>\t              linux-x86_64 or windows-x86_64
    --backend-mode <mode>\t          scalar, sse2, avx2, or avx512
    --opt-level <0|1|2|s>|-Os\t            Optimizer level (source default 1; package release 2, dev 0)
    --debug, -g\t                    Emit line tables and linker debug information
    --backtrace\t                    Alias for --debug (includes fatal-backtrace metadata)
    --max-errors <n>\t               Errors reported per compiled root before stopping (1 to 1000000; default 50)
    --stdlib-root <dir>\t            Search root for stdlib/... imports
    --cfg <name>\t                   Enable a repeatable compile-time cfg predicate name
    --link-lib <name>\t              Link a named native library for source runs
    --link-search <dir>\t            Add a native linker library search directory for source runs
    --link-arg <arg>\t               Pass a raw native linker argument for source runs
    --sysroot <dir>\t                Select a prebuilt stdlib sysroot
    --no-prebuilt-stdlib\t           Skip prebuilt stdlib discovery
"
    ""))

(define (cli-test-page) : CommandPage
  (CommandPage
    "test"
    "Run or check inline tests"
    ""
    "Usage:
    typelisp test [--check] [--filter <substring>|--exact <name>] [--include-ignored] [--include-slow] [--shuffle [--seed <u64>]] [<file.tl>] [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--target <target>] [--cfg <name>...] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>]
    typelisp test [--check] [--filter <substring>|--exact <name>] [--include-ignored] [--include-slow] [--shuffle [--seed <u64>]] --batch <inputs.txt> [--combined] [--target <target>] [--cfg <name>...] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>] [--prefix-cache-stats]
    typelisp test --list [--filter <substring>|--exact <name>] [--include-ignored] [--include-slow] [--shuffle [--seed <u64>]] [<file.tl>] [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--batch <inputs.txt>] [--cfg <name>...] [--stdlib-root <dir>...] [--max-errors <n>]

Summary:
    Run or typecheck inline `(test ...)` declarations.
"
    "    --check\t                        Typecheck inline tests without running them
    --filter <substring>\t           Select inline-test names and package integration paths containing text
    --exact <name>\t                 Select one complete inline-test name or package integration path
    --include-ignored\t              Run tests annotated with `(:ignore \"reason\")`
    --include-slow\t                 Run tests annotated with `(:slow)`
    --shuffle\t                      Shuffle selected tests and print the replay seed
    --seed <u64>\t                   Replay `--shuffle` with an unsigned 64-bit decimal seed
    --list\t                         List selected test names, locations, and states without running them
    --batch <file>\t                 Read newline-separated inline-test input paths; runs them unless --check
    --combined\t                     Compile a --batch run into one dispatched harness
    --isolation <process|in-process>\t  Run one child per case (default) or one suite per source
    --timeout-ms <N>\t               Per-case deadline in process mode (default 60000)
    --suite-timeout-ms <N>\t         Deadline for the whole inline test invocation
    --show-output <failures|all|none>\t  Show captured test streams (default failures)
    --fail-fast\t                    Stop launching cases after the first unexpected failure
    --jobs <auto|N>\t                Limit concurrent test processes to auto or 1 to 64 (default 1)
    --verbose\t                      Report effective jobs and staging usage
    --message-format <human|json>\t  Write versioned NDJSON test events to stdout in json mode
    --junit <path>\t                 Also write a JUnit XML report atomically to path
    --prefix-cache-stats\t           Print typecheck prefix-cache stats for a batch
    --manifest-path <file>\t         Defaults to nearest typelisp.pkg upward when no file is provided
    --profile dev|release\t          Package profile (default dev)
    --release\t                      Alias for --profile release
    --locked\t                       Require the complete typelisp.lock; never rewrite it
    --offline\t                      Run no remote Git operation; use lock pins and cached sources
    --frozen\t                       --locked and --offline, and leave the package cache unchanged
    --update-lock\t                  Refresh remote pins and rewrite typelisp.lock
    --target <target>\t              linux-x86_64 or windows-x86_64
    --cfg <name>\t                   Enable a repeatable compile-time cfg predicate name
    --backend-mode <mode>\t          scalar, sse2, avx2, or avx512
    --opt-level <0|1|2|s>|-Os\t            Select selfhost test harness optimization
    --debug, -g\t                    Emit harness debug and fatal-backtrace metadata
    --backtrace\t                    Alias for --debug
    --max-errors <n>\t               Errors reported per compiled root before stopping (1 to 1000000; default 50)
    --stdlib-root <dir>\t            Search root for stdlib/... imports
    --sysroot <dir>\t                Select a prebuilt stdlib sysroot
    --no-prebuilt-stdlib\t           Skip prebuilt stdlib discovery
"
    ""))

(define (cli-tree-page) : CommandPage
  (CommandPage
    "tree"
    "Show the package's declared and active dependencies"
    ""
    "Usage:
    typelisp tree [--manifest-path <typelisp.pkg>] [--target <target>] [--dependency-context normal|test] [--invert <selector>|--duplicates]

Summary:
    List the root package's direct dependencies in manifest order: alias,
    package, source, exact locked commit, and whether each is active, omitted
    (with the reason), or unresolved. Reads the manifest, typelisp.lock, and the
    package cache only; nothing is fetched, written, built, or run.
"
    "    --manifest-path <file>\t         Defaults to nearest typelisp.pkg upward
    --target <target>\t              linux-x86_64 or windows-x86_64 (default host)
    --dependency-context <normal|test>\t  Dependency context (default test)
    --invert <selector>\t            Show the edges that reach one dependency, by alias or package name
    --duplicates\t                   Show only sources shared by aliases and names with several sources
"
    ""))

(define (cli-metadata-page) : CommandPage
  (CommandPage
    "metadata"
    "Print the package graph as one versioned JSON document"
    ""
    "Usage:
    typelisp metadata [--manifest-path <typelisp.pkg>] [--target <target>] [--profile <name>|--release] [--cfg <name>]...

Summary:
    Print one JSON document (schema_version 1) on stdout: packages with
    sources, exact commits and planned artifacts, declared edges with their
    activation, the effective configuration with origins, and the ordered
    production native-link plan from manifest declarations. Reads the
    manifest, typelisp.lock, and the package cache only; nothing is fetched,
    written, built, or run.
"
    "    --manifest-path <file>\t         Defaults to nearest typelisp.pkg upward
    --target <target>\t              linux-x86_64 or windows-x86_64 (default host)
    --profile <name>\t               Package profile (default dev)
    --release\t                      Select the release profile
    --cfg <name>\t                   Add a compile-time cfg flag
"
    ""))

(define (cli-help-page) : CommandPage
  (CommandPage
    "help"
    "Look up command, language, and diagnostic topics"
    "borrowing modules diagnostics"
    "Usage:
    typelisp help [<command>|borrowing|modules|diagnostics|<code>]

Summary:
    Look up a command, SPEC topic, or diagnostic explanation.
"
    ""
    ""))

(define (cli-completions-page) : CommandPage
  (CommandPage
    "completions"
    "Generate completion scripts for interactive shells"
    "bash zsh fish powershell"
    "Usage:
    typelisp completions <bash|zsh|fish|powershell>

Summary:
    Generate a shell completion script.
"
    ""
    ""))

(define (cli-reference-page) : CommandPage
  (CommandPage
    "reference"
    "Generate the command reference or man page"
    "markdown man"
    "Usage:
    typelisp reference [markdown|man]

Summary:
    Print the command reference in Markdown (default) or man source.
"
    ""
    ""))

(define (cli-toolchain-page) : CommandPage
  (CommandPage
    "toolchain"
    "Discover an installed toolchain for explicit import"
    "discover-linux import-windows discover-windows show"
    "Usage:
    typelisp toolchain discover-linux --driver <path> --dialect <gcc|clang> --scratch <dir> --runtime-floor <ver> [--profile-id <id>] [--out-dir <dir>] [--store]
    typelisp toolchain import-windows --vc-lib <dir> --ucrt-lib <dir> --um-lib <dir> --linker <path> --archiver <path> --toolset-version <v> --sdk-version <v> [options]
    typelisp toolchain discover-windows --sdk-root <dir> (--vs-root <dir> | --vswhere <path> --scratch <dir>) [options]
    typelisp toolchain show [--machine] [--local]

Commands:
    discover-linux    Probe one x86-64 Linux GCC or Clang driver in a clean
                      environment, print the discovered import request, then
                      import it and print one sealed profile fingerprint or
                      unsupported reason per output mode
    import-windows    Pin explicit x64 MSVC/UCRT library roots and tools (VS,
                      SDK or xwin-style trees) and print the imported profiles;
                      nothing is executed
    discover-windows  Derive those roots from one Visual Studio installation,
                      named directly or selected through a caller-named vswhere,
                      and one Windows SDK root, then import them
    show              List the stored profiles by logical identity

Summary:
    PATH is never searched. Probes run with an empty environment in a new
    private directory inside --scratch, removed afterwards; nothing else in
    --scratch is written. Discovery never picks the newest of several
    installations or SDK versions: name one exactly.
    No command a Linux driver emits is executed. The libc runtime floor of
    discover-linux is declared by the caller, never discovered.
    --store keeps each imported profile, after a byte-identical canonical
    round trip, with the machine-local bindings of its roots in
    toolchain-profiles beside the user configuration ($XDG_CONFIG_HOME/typelisp,
    else ~/.config/typelisp; %APPDATA%\\typelisp on Windows), one record per
    profile id and mode, replaced atomically; an identical import leaves the
    record untouched. Reimport after moving or changing a toolchain. Nothing
    stored is discovered again or repaired. show redacts local roots unless
    --local.
"
    "    --driver <path>	                discover-linux: absolute path of the driver to probe
    --dialect <gcc|clang>	          discover-linux: declared driver command-line dialect
    --scratch <dir>	                Existing absolute directory for private probe files
    --runtime-floor <ver>	          discover-linux: declared libc runtime floor, MAJOR.MINOR[.PATCH]
    --out-dir <dir>	                discover-linux: existing directory to write each sealed profile frame into
    --vc-lib <dir>	                 import-windows: VC toolset lib/x64 directory
    --ucrt-lib <dir>	               import-windows: SDK UCRT x64 library directory
    --um-lib <dir>	                 import-windows: SDK UM x64 library directory
    --compiler <path>	              import-windows: compiler identity to pin
    --linker <path>	                import-windows: linker identity to pin
    --archiver <path>	              import-windows: archiver identity to pin
    --assembler <path>	             import-windows: assembler identity to pin
    --vs-root <dir>	                discover-windows: Visual Studio installation
    --vswhere <path>	               discover-windows: trusted vswhere.exe to run
    --instance <id|path>	           discover-windows: vswhere instance to select
    --prerelease	                   discover-windows: admit prerelease instances
    --sdk-root <dir>	               discover-windows: Windows SDK root
    --arch <x64>	                   discover-windows: host and target architecture
    --probe-crt	                    discover-windows: run the four CRT probes
    --family <msvc|llvm>	           Tool family (default msvc)
    --toolset-version <v>	          Exact VC toolset version
    --sdk-version <v>	              Exact Windows SDK version
    --crt-modes <list>	             Comma list of md, mdd, mt, mtd (default all)
    --profile-id <id>	              Profile id prefix (default linux-<dialect> or windows-msvc)
    --store	                        Store each imported profile in the configuration root
    --machine	                      show: print the versioned JSON form
    --local	                        show: reveal the bound local roots
"
    ""))

(define (page-at [index : i64]) : CommandPage
  (match index
    [0 (cli-assemble-page)]
    [1 (cli-build-page)]
    [2 (cli-cache-page)]
    [3 (cli-check-page)]
    [4 (cli-clean-page)]
    [5 (cli-config-page)]
    [6 (cli-compile-page)]
    [7 (cli-doc-page)]
    [8 (cli-expand-page)]
    [9 (cli-explain-page)]
    [10 (cli-fetch-page)]
    [11 (cli-fmt-page)]
    [12 (cli-header-page)]
    [13 (cli-init-page)]
    [14 (cli-inspect-page)]
    [15 (cli-lint-page)]
    [16 (cli-lsp-page)]
    [17 (cli-metadata-page)]
    [18 (cli-new-page)]
    [19 (cli-repl-page)]
    [20 (cli-run-page)]
    [21 (cli-test-page)]
    [22 (cli-toolchain-page)]
    [23 (cli-tree-page)]
    [24 (cli-help-page)]
    [25 (cli-completions-page)]
    [26 (cli-reference-page)]
    [_ (CommandPage "" "" "" "" "" "")]))

(define (page [name : (& str)]) : CommandPage
  (let
    [index : i64 0]
    (while true
      (let
        [entry : CommandPage (page-at index)]
        (when
          (or (string.eq (& entry.name) "") (string.eq (& entry.name) name))
          (return entry))
        (+= index 1)))
    (page-at -1)))

(define (command-listing) : String
  (let
    [index : i64 0]
    [out : String ""]
    (while true
      (let
        [entry : CommandPage (page-at index)]
        (when (string.eq (& entry.name) "") (break))
        (set!
          out
          (str_cat.str-cat
            out
            "    typelisp "
            (string.copy (& entry.name))
            (string.substring
              "               "
              0
              (if (< (string.string-length (& entry.name)) 15)
                (- 15 (string.string-length (& entry.name)))
                1))
            entry.summary
            "\n"))
        (+= index 1)))
    out))

(define (render-help [entry : (& CommandPage)]) : String
  (if (string.eq (& entry.options) "")
    (string.copy (& entry.intro))
    (let
      [rows : String (string.copy (& entry.options))]
      (while (string.contains-char (& rows) '\t')
        (set! rows (string.replace rows "\t" "")))
      (string.concat4-borrowed
        (& entry.intro)
        "\nOptions:\n"
        (& rows)
        (& entry.footer)))))

(define (command-help [name : (& str)]) : String
  (render-help (& (page name))))