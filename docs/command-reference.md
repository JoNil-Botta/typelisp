# TypeLisp command reference

```text
Synopsis:
    typelisp - A typed Lisp/Scheme dialect with x86_64 backend

Usage:
    typelisp <command> [options]
    typelisp <command> --help

Commands:
    typelisp assemble       Assemble compiler output into an ELF or COFF object
    typelisp build          Build a source file or package artifact
    typelisp cache          Inspect and prune the package cache
    typelisp check          Type check a source file or package
    typelisp clean          Remove build artifacts
    typelisp config         Show effective build configuration
    typelisp compile        Generate assembly or IR
    typelisp doc            Generate documentation or run doc tests
    typelisp expand         Show the checked expansion of a macro invocation
    typelisp explain        Explain a diagnostic code
    typelisp fetch          Fetch package dependency sources without compiling
    typelisp fmt            Format source files or a package
    typelisp header         Render the C header of a source file's C exports
    typelisp init           Scaffold a package in the current directory
    typelisp inspect        Inspect a TypeLisp comptime image
    typelisp lint           Lint source files or a package
    typelisp lsp            Start stdio LSP diagnostics server
    typelisp metadata       Print the package graph as one versioned JSON document
    typelisp new            Scaffold a new package directory
    typelisp repl           Start minimal stdio REPL
    typelisp run            Compile, link, and run a source file or package
    typelisp test           Run or check inline tests
    typelisp toolchain      Discover an installed toolchain for explicit import
    typelisp tree           Show the package's declared and active dependencies
    typelisp help           Look up command, language, and diagnostic topics
    typelisp completions    Generate completion scripts for interactive shells
    typelisp reference      Generate the command reference or man page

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
```

## typelisp assemble

```text
Usage:
    typelisp assemble <file.s> -o <file.o> [--target linux-x86_64|windows-x86_64]

Summary:
    Assemble final TypeLisp x86-64 assembly into a relocatable ELF or COFF object.

Options:
    -o <file.o>                    Object output path
    --target <target>              Object target
```

## typelisp build

```text
Usage:
    typelisp build <file.tl> [-o <exe>] [--debug|-g|--backtrace] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>] [--cfg <name>...]
    typelisp build [--deps-only] [--manifest-path <typelisp.pkg>] [--debug|-g|--backtrace] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>] [--cfg <name>...]

Summary:
    Build a source file or package artifact.
    A cross build uses stdlib source when automatic discovery finds no target
    install. Closed builds, including --debug builds, can use the built-in PE
    and ELF linkers.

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
    --locked                       Require the complete typelisp.lock; never rewrite it
    --offline                      Run no remote Git operation; use lock pins and cached sources
    --frozen                       --locked and --offline, and leave the package cache unchanged
    --update-lock                  Refresh remote pins and rewrite typelisp.lock
    --link-lib <name>              Link a named native library for source builds
    --link-search <dir>            Add a native linker library search directory
    --link-arg <arg>               Pass a raw native linker argument
    --link-explain <file>          Write why the internal linker kept or dropped each input
    --cfg <name>                   Enable a repeatable compile-time cfg predicate name
    --max-errors <n>               Errors reported per compiled root before stopping (1 to 1000000; default 50)
    --stdlib-root <dir>            Search root for stdlib/... imports
    --sysroot <dir>                Require the selected target bundle in this sysroot
    --no-prebuilt-stdlib           Skip prebuilt stdlib discovery
```

## typelisp cache

```text
Usage:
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

Options:
    --manifest-path <path>        Select a package manifest
    --apply                       Quarantine the prune candidates (prune only)
    --message-format <human|json> Write schema-1 NDJSON with json

Location, status, verify and prune without --apply are read-only.
Status observes metadata without verifying source integrity.
Verify exits nonzero if any locked checkout fails verification.
Prune skips entries that a running build or worker is using.
```

## typelisp check

```text
Usage:
    typelisp check [<file.tl>] [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--target <target>] [--cfg <name>...] [--stdlib-root <dir>...] [--max-errors <n>]
    typelisp check --batch <inputs.txt> [--target <target>] [--cfg <name>...] [--stdlib-root <dir>...] [--max-errors <n>]

Summary:
    Type check a source file or package.

Options:
    --message-format <human|json|json-telemetry>  Write NDJSON events to stdout in JSON modes
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward
    --profile dev|release          Package dependency profile (default dev)
    --release                      Alias for --profile release
    --locked                       Require the complete typelisp.lock; never rewrite it
    --offline                      Run no remote Git operation; use lock pins and cached sources
    --frozen                       --locked and --offline, and leave the package cache unchanged
    --update-lock                  Refresh remote pins and rewrite typelisp.lock
    --batch <file>                 Read newline-separated input paths and emit framed per-entry results
    --target <target>              linux-x86_64 or windows-x86_64
    --cfg <name>                   Enable a compile-time cfg predicate name
    --backend-mode <mode>          Validate scalar, sse2, avx2, or avx512; no code is emitted
    --opt-level <0|1|2|s>|-Os            Validate optimizer selection; no code is emitted
    --debug, -g, --backtrace        Accept debug selection; no code is emitted
    --max-errors <n>               Errors reported per compiled root before stopping (1 to 1000000; default 50)
    --stdlib-root <dir>            Search root for stdlib/... imports
    --sysroot <dir>                Select a prebuilt stdlib sysroot
    --no-prebuilt-stdlib           Skip prebuilt stdlib discovery
```

## typelisp clean

```text
Usage:
    typelisp clean [<file.tl>] [--manifest-path <typelisp.pkg>] [--dry-run]
    typelisp clean --experiments [--manifest-path <typelisp.pkg>] [--dry-run]

Summary:
    Remove source, package, or dedicated ad-hoc experiment artifacts.

Options:
    --dry-run                      List artifacts without deleting them
    --experiments                  Remove only target/exp at the package root
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward
    --message-format <human|json>  Write versioned NDJSON events to stdout in json mode
```

## typelisp config

```text
Usage:
    typelisp config show [<file.tl> | --manifest-path <typelisp.pkg>] [options]

Summary:
    Explain what build would use. Without a source file, discover the nearest
    typelisp.pkg from the current directory.

Options:
    --lint                          Explain resolved lint policy and baseline
    --baseline <file>              Explain a baseline check override with --lint
    --generate-baseline <file>     Explain a baseline generation override with --lint
    --baseline-ratchet <report|stale>  Explain a baseline ratchet override with --lint
    --check                         Enable legacy enforcement with --lint
    --name-case                     Enable name-case warnings with --lint
    --redundant-begin               Enable redundant-begin warnings with --lint
    --manual-result-propagation     Enable manual-result-propagation warnings with --lint
    --redundant-function-name       Enable redundant-function-name warnings with --lint
    --deprecated-string-concat      Enable string-concat warnings with --lint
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
    --locked, --offline            Select the package policy
    --frozen, --update-lock        Select the package policy
    --deps-only                    Explain a dependency-only package build
    -o <exe>                       Select the source build output path
    --link-lib <name>              Link a named native library for source builds
    --link-search <dir>            Add a source linker search path
    --link-arg <arg>               Pass a raw source linker argument
```

## typelisp compile

```text
Usage:
    typelisp compile <file.tl> [-o <file>] [--debug|-g|--backtrace] [--emit-ir | --dump-ir [after-<pass>] | --emit-tli] [--verify-ir] [--trace-passes] [--pic | --no-entry] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>] [--extra-tli <file>...] [--cfg <name>...] [--profile-allocations]
    typelisp compile --batch <input-output-list> [--debug|-g|--backtrace] [--no-entry] [--verify-ir] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>] [--extra-tli <file>...] [--cfg <name>...] [--prefix-cache-stats] [--profile-allocations]
    typelisp compile --batch <artifact-list> --windows-coff-plan <result-plan> --target windows-x86_64 [--debug|-g|--backtrace] [--no-entry] [--verify-ir] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>] [--extra-tli <file>...] [--cfg <name>...] [--prefix-cache-stats] [--profile-allocations]

Summary:
    Generate assembly, an IR summary, a deterministic textual IR dump, or a metadata-only .tli bundle.
    Each output is written beside its destination and renamed over it, so a failed compile leaves an
    existing output's bytes unchanged. The output's directory must therefore be writable even when
    the output file is; a symlink output is replaced by a regular file instead of written through;
    and a replaced output takes a newly created file's permissions.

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
    --max-errors <n>               Errors reported per compiled root before stopping (1 to 1000000; default 50)
    --stdlib-root <dir>            Search root for stdlib/... imports
    --extra-tli <file>             Preload a metadata-only .tli bundle for non-stdlib imports (repeatable)
    --cfg <name>                   Enable a compile-time cfg predicate name
    --sysroot <dir>                Select a prebuilt stdlib sysroot
    --no-prebuilt-stdlib           Skip prebuilt stdlib discovery
```

## typelisp doc

```text
Usage:
    typelisp doc <file.tl> [<out.md>|-o <out.md>] [--stdlib-root <dir>...] [--max-errors <n>]
    typelisp doc [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--open] [--no-deps]
    typelisp doc -o <out.md> [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--stdlib-root <dir>...] [--max-errors <n>]
    typelisp doc --test [<file.tl>...] [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--stdlib-root <dir>...] [--max-errors <n>]
    typelisp doc --test --batch <inputs.txt> [--stdlib-root <dir>...] [--max-errors <n>] [--prefix-cache-stats]
    typelisp doc --html <file.tl> [<imported.tl>...] <out.html>
    typelisp doc --load <file.tl> <out.md> [--stdlib-root <dir>...]

Summary:
    Generate documentation or check TypeLisp fenced examples.

Options:
    --html                         Generate HTML from the listed inputs
    --load                         Generate Markdown with imported sources
    -o <out.md>                    Preserve single-file Markdown output; omit for target/doc/index.html
    --open                         Open the generated local HTML index when a graphical session is available
    --no-deps                      Generate documentation for the root package only
    --test                         Check TypeLisp fenced examples in docs
    --batch <file>                 Read newline-separated doc-test input paths
    --prefix-cache-stats           Print typecheck prefix-cache stats for a batch
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward for package docs
    --profile dev|release          Dependency profile for package doctests (default dev)
    --release                      Alias for --profile release
    --locked                       Require the complete typelisp.lock; never rewrite it
    --offline                      Run no remote Git operation; use lock pins and cached sources
    --frozen                       --locked and --offline, and leave the package cache unchanged
    --update-lock                  Refresh remote pins and rewrite typelisp.lock
    --max-errors <n>               Errors reported per compiled root before stopping (1 to 1000000; default 50)
    --stdlib-root <dir>            Search root for stdlib/... imports
    --message-format <human|json>  Write versioned NDJSON events to stdout in json mode

Output:
    Package docs default to the offline HTML site target/doc/index.html beside the manifest.
    Explicit -o remains deterministic single-file Markdown output and cannot be combined with --open.
```

## typelisp expand

```text
Usage:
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

Options:
    --message-format <human|json>  Write versioned macro records to stdout in json mode
    --at <line>:<column>           1-based position inside the invocation
    --max-bytes <n>                Truncate the rendered expansion (default 65536)
    --max-depth <n>                Elide forms and skip invocations nested deeper (default 256)
    --generated-declarations       List the declarations invocations generated
    --types                        List generated declarations with their resolved types
    --manifest-path <file>         Inspect a source of this package, the entry by default
    --dependency-macros-from-source Run the dependencies' macros in source CTFE
    --target <target>              linux-x86_64 or windows-x86_64
    --cfg <name>                   Enable a compile-time cfg predicate name
    --backend-mode <mode>          Validate scalar, sse2, avx2, or avx512; no code is emitted
    --opt-level <0|1|2|s>|-Os            Validate optimizer selection; no code is emitted
    --debug, -g, --backtrace        Accept debug selection; no code is emitted
    --stdlib-root <dir>            Search root for stdlib/... imports
```

## typelisp explain

```text
Usage:
    typelisp explain <code> [--message-format <human|json>]
    typelisp explain --list [--message-format <human|json>]
    typelisp explain --search <term> [--message-format <human|json>]

Summary:
    Explain, list, or search TypeLisp diagnostic codes. Code lookup is
    ASCII case-insensitive.

Options:
    --list                         List diagnostic codes
    --search <term>                Search diagnostic explanations
    --message-format <human|json> Write schema-1 NDJSON with json
```

## typelisp fetch

```text
Usage:
    typelisp fetch [--manifest-path <typelisp.pkg>] [--target <target>] [--dependency-context normal|test] [--locked|--offline|--frozen|--update-lock]

Summary:
    Resolve the package's active remote dependencies for one target and
    dependency context (default test, which includes normal), publish verified
    exact sources to the package cache, and maintain typelisp.lock as the
    policy permits. Nothing is compiled, linked, or run.

Options:
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward
    --target <target>              linux-x86_64 or windows-x86_64 (default host)
    --dependency-context <normal|test>  Dependency context (default test)
    --locked                       Require the complete typelisp.lock; never rewrite it
    --offline                      Run no remote Git operation; use lock pins and cached sources
    --frozen                       --locked and --offline, and leave the package cache unchanged
    --update-lock                  Refresh remote pins and rewrite typelisp.lock
```

## typelisp fmt

```text
Usage:
    typelisp fmt [<file.tl>...] [--check] [--manifest-path <typelisp.pkg>] [--target <target>] [--cfg <name>...] [--stdlib-root <dir>...]

Summary:
    Format source files or every source in a package.

Options:
    --check                        Report files that would change without writing them
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward
    --target <target>              Validate target; formatting retains all target branches
    --cfg <name>                   Accept cfg selection; every CST branch remains formatted
    --stdlib-root <dir>            Accepted but unused; formatting does not load imports
```

## typelisp header

```text
Usage:
    typelisp header <file.tl> --export <name>... [--out <file>] [--emit-abi] [--target <target>] [--cfg <name>...] [--stdlib-root <dir>...]

Summary:
    Check a source file and print the deterministic C header for the named
    C exports: functions carrying (:export-symbol "<name>") that --export
    names. Rendering never assembles, links or needs a C compiler.

Options:
    --export <name>                Export the function with this :export-symbol name (repeatable)
    --out <file>                   Write the header to a file instead of stdout
    --emit-abi                     Print the canonical C ABI table instead of the header
    --target <target>              linux-x86_64 or windows-x86_64
    --cfg <name>                   Enable a compile-time cfg predicate name
    --backend-mode <mode>          Validate scalar, sse2, avx2, or avx512; no code is emitted
    --opt-level <0|1|2|s>|-Os            Validate optimizer selection; no code is emitted
    --debug, -g, --backtrace        Accept debug selection; no code is emitted
    --stdlib-root <dir>            Search root for stdlib/... imports
```

## typelisp init

```text
Usage:
    typelisp init [options] (<name> | --name <name>)

Summary:
    Scaffold a package in the current directory.

Options:
    --name <name>                   Supply the package name instead of a positional name
    --resume                        Resume an interrupted scaffold with matching files
    --lib                           Scaffold a static library (default binary)
    --layout <src|flat>             Place source under src/ (default) or in the package root
    --readme                        Include a README
    --license 0BSD                  Include the Zero-Clause BSD license
    --ci github                     Include Linux and Windows GitHub Actions checks
    --no-tests                      Omit the sample inline test
    --lint-policy                   Set the project redundant-begin rule to deny
    --dry-run                       Preview the planned files without writing them
    --message-format <human|json>   Write versioned NDJSON events in json mode
```

## typelisp inspect

```text
Usage:
    typelisp inspect <file.tli|file.tlci|embedded:stdlib.tlci>
    typelisp inspect sysroot [--sysroot <dir>] [--no-prebuilt-stdlib] [--target <target>]

Summary:
    Inspect a TypeLisp module interface or comptime image.

Options:
    --message-format <human|json>  Write a versioned tlci-image record to stdout in json mode
    --sysroot <dir>                Select a prebuilt stdlib sysroot
    --no-prebuilt-stdlib           Skip prebuilt stdlib discovery
    --target <target>              Select the target sysroot
```

## typelisp lint

```text
Usage:
    typelisp lint [<file.tl>...] [--check | --baseline <file> | --generate-baseline <file>] [--format <rich|flat>] [--deprecated-string-concat] [--redundant-function-name] [--redundant-begin] [--manual-result-propagation] [--prefer-dotted-field] [--name-case] [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--target <target>] [--cfg <name>...] [--stdlib-root <dir>...] [--max-errors <n>] [--extra-tli <file>...] [--baseline-ratchet <report|stale>] [--baseline-root <dir>] [--baseline-package <name>] [--baseline-generated <path>...] [--fix | --fix-dry-run] [--fix-include-maybe-incorrect]

Summary:
    Lint source files or every source in a package.

Options:
    --message-format <human|json>  Write versioned NDJSON events to stdout in json mode
    --generate-baseline <file>      Write a baseline artifact for this source set
    --baseline <file>               Check findings against a baseline artifact
    --baseline-ratchet <report|stale>  Report stale entries or fail on them
    --baseline-root <dir>           Use this directory as the source path root
    --baseline-package <name>       Set the portable package identity
    --baseline-generated <path>     Mark a package-relative source as generated (repeatable)
    --check                        Exit non-zero for findings (incompatible with an active baseline)
    --fix                          Apply the offered fixes, formatted and rechecked, in one transaction
    --fix-dry-run                  Print the diff --fix would apply; exit 1 when it would change a file
    --fix-include-maybe-incorrect  Also apply fixes marked maybe-incorrect
    --format <rich|flat>           Rich source diagnostics (default) or stable line output
    --deprecated-string-concat     Enable staged string concat deprecation lint
    --redundant-function-name      Enable staged redundant module-prefix lint
    --redundant-begin              Enable staged redundant begin lint
    --manual-result-propagation    Enable staged manual Result propagation lint (inventory summary on stderr)
    --prefer-dotted-field          Deprecated compatibility flag; dotted fields are required
    --name-case                    Enable staged declaration/binder casing lints
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward
    --profile dev|release          Package dependency profile (default dev)
    --release                      Alias for --profile release
    --locked                       Require the complete typelisp.lock; never rewrite it
    --offline                      Run no remote Git operation; use lock pins and cached sources
    --frozen                       --locked and --offline, and leave the package cache unchanged
    --update-lock                  Refresh remote pins and rewrite typelisp.lock
    --target <target>              linux-x86_64 or windows-x86_64
    --cfg <name>                   Enable a compile-time cfg predicate name
    --backend-mode <mode>          Validate scalar, sse2, avx2, or avx512; no code is emitted
    --opt-level <0|1|2|s>|-Os            Validate optimizer selection; no code is emitted
    --debug, -g, --backtrace        Accept debug selection; no code is emitted
    --max-errors <n>               Errors reported per compiled root before stopping (1 to 1000000; default 50)
    --stdlib-root <dir>            Search root for stdlib/... imports
    --extra-tli <file>             Load dependency interfaces that match each file's cfg
```

## typelisp lsp

```text
Usage:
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
```

## typelisp metadata

```text
Usage:
    typelisp metadata [--manifest-path <typelisp.pkg>] [--target <target>] [--profile <name>|--release] [--cfg <name>]...

Summary:
    Print one JSON document (schema_version 1) on stdout: packages with
    sources, exact commits and planned artifacts, declared edges with their
    activation, the effective configuration with origins, and the ordered
    production native-link plan from manifest declarations. Reads the
    manifest, typelisp.lock, and the package cache only; nothing is fetched,
    written, built, or run.

Options:
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward
    --target <target>              linux-x86_64 or windows-x86_64 (default host)
    --profile <name>               Package profile (default dev)
    --release                      Select the release profile
    --cfg <name>                   Add a compile-time cfg flag
```

## typelisp new

```text
Usage:
    typelisp new [options] <destination>

Summary:
    Scaffold a new package directory.

Options:
    --name <name>                   Override the package name inferred from the destination
    --lib                           Scaffold a static library (default binary)
    --layout <src|flat>             Place source under src/ (default) or in the package root
    --readme                        Include a README
    --license 0BSD                  Include the Zero-Clause BSD license
    --ci github                     Include Linux and Windows GitHub Actions checks
    --no-tests                      Omit the sample inline test
    --lint-policy                   Set the project redundant-begin rule to deny
    --dry-run                       Preview the planned files without writing them
    --message-format <human|json>   Write versioned NDJSON events in json mode
```

## typelisp repl

```text
Usage:
    typelisp repl

Summary:
    Start the TypeLisp REPL.

REPL Commands:
    .help                          Show REPL command help
    .type <expr>                   Print the inferred type without running code
    .load <file>                   Load declarations from a source file
    .exit                          Exit the REPL
```

## typelisp run

```text
Usage:
    typelisp run <file.tl> [--debug|-g|--backtrace] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>] [--cfg <name>...] [-- args...]
    typelisp run [--manifest-path <typelisp.pkg>] [--debug|-g|--backtrace] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--target <target>] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>] [--cfg <name>...] [-- args...]

Summary:
    Compile, link, and run a source file or package binary.

Options:
    --message-format <human|json>  Write NDJSON to stdout and program output to stderr in json mode
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward for package runs
    --profile dev|release          Package build profile (default dev)
    --release                      Alias for --profile release
    --locked                       Require the complete typelisp.lock; never rewrite it
    --offline                      Run no remote Git operation; use lock pins and cached sources
    --frozen                       --locked and --offline, and leave the package cache unchanged
    --update-lock                  Refresh remote pins and rewrite typelisp.lock
    --target <target>              linux-x86_64 or windows-x86_64
    --backend-mode <mode>          scalar, sse2, avx2, or avx512
    --opt-level <0|1|2|s>|-Os            Optimizer level (source default 1; package release 2, dev 0)
    --debug, -g                    Emit line tables and linker debug information
    --backtrace                    Alias for --debug (includes fatal-backtrace metadata)
    --max-errors <n>               Errors reported per compiled root before stopping (1 to 1000000; default 50)
    --stdlib-root <dir>            Search root for stdlib/... imports
    --cfg <name>                   Enable a repeatable compile-time cfg predicate name
    --link-lib <name>              Link a named native library for source runs
    --link-search <dir>            Add a native linker library search directory for source runs
    --link-arg <arg>               Pass a raw native linker argument for source runs
    --sysroot <dir>                Select a prebuilt stdlib sysroot
    --no-prebuilt-stdlib           Skip prebuilt stdlib discovery
```

## typelisp test

```text
Usage:
    typelisp test [--check] [--filter <substring>|--exact <name>] [--include-ignored] [--include-slow] [--shuffle [--seed <u64>]] [<file.tl>] [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--target <target>] [--cfg <name>...] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>]
    typelisp test [--check] [--filter <substring>|--exact <name>] [--include-ignored] [--include-slow] [--shuffle [--seed <u64>]] --batch <inputs.txt> [--combined] [--target <target>] [--cfg <name>...] [--backend-mode <mode>] [--opt-level <0|1|2|s>|-Os] [--stdlib-root <dir>...] [--max-errors <n>] [--prefix-cache-stats]
    typelisp test --list [--filter <substring>|--exact <name>] [--include-ignored] [--include-slow] [--shuffle [--seed <u64>]] [<file.tl>] [--manifest-path <typelisp.pkg>] [--profile dev|release] [--release] [--locked|--offline|--frozen|--update-lock] [--batch <inputs.txt>] [--cfg <name>...] [--stdlib-root <dir>...] [--max-errors <n>]

Summary:
    Run or typecheck inline `(test ...)` declarations.

Options:
    --check                        Typecheck inline tests without running them
    --filter <substring>           Select inline-test names and package integration paths containing text
    --exact <name>                 Select one complete inline-test name or package integration path
    --include-ignored              Run tests annotated with `(:ignore "reason")`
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
    --jobs <auto|N>                Limit concurrent test processes to auto or 1 to 64 (default 1)
    --verbose                      Report effective jobs and staging usage
    --message-format <human|json>  Write versioned NDJSON test events to stdout in json mode
    --junit <path>                 Also write a JUnit XML report atomically to path
    --prefix-cache-stats           Print typecheck prefix-cache stats for a batch
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward when no file is provided
    --profile dev|release          Package profile (default dev)
    --release                      Alias for --profile release
    --locked                       Require the complete typelisp.lock; never rewrite it
    --offline                      Run no remote Git operation; use lock pins and cached sources
    --frozen                       --locked and --offline, and leave the package cache unchanged
    --update-lock                  Refresh remote pins and rewrite typelisp.lock
    --target <target>              linux-x86_64 or windows-x86_64
    --cfg <name>                   Enable a repeatable compile-time cfg predicate name
    --backend-mode <mode>          scalar, sse2, avx2, or avx512
    --opt-level <0|1|2|s>|-Os            Select selfhost test harness optimization
    --debug, -g                    Emit harness debug and fatal-backtrace metadata
    --backtrace                    Alias for --debug
    --max-errors <n>               Errors reported per compiled root before stopping (1 to 1000000; default 50)
    --stdlib-root <dir>            Search root for stdlib/... imports
    --sysroot <dir>                Select a prebuilt stdlib sysroot
    --no-prebuilt-stdlib           Skip prebuilt stdlib discovery
```

## typelisp toolchain

```text
Usage:
    typelisp toolchain discover-linux --driver <path> --dialect <gcc|clang> --scratch <dir> --runtime-floor <ver> [--profile-id <id>] [--out-dir <dir>]
    typelisp toolchain import-windows --vc-lib <dir> --ucrt-lib <dir> --um-lib <dir> --linker <path> --archiver <path> --toolset-version <v> --sdk-version <v> [options]
    typelisp toolchain discover-windows --sdk-root <dir> (--vs-root <dir> | --vswhere <path> --scratch <dir>) [options]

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

Summary:
    PATH is never searched. Probes run with an empty environment in a new
    private directory inside --scratch, removed afterwards; nothing else in
    --scratch is written. Discovery never picks the newest of several
    installations or SDK versions: name one exactly.
    No command a Linux driver emits is executed. The libc runtime floor of
    discover-linux is declared by the caller, never discovered.

Options:
    --driver <path>                discover-linux: absolute path of the driver to probe
    --dialect <gcc|clang>          discover-linux: declared driver command-line dialect
    --scratch <dir>                Existing absolute directory for private probe files
    --runtime-floor <ver>          discover-linux: declared libc runtime floor, MAJOR.MINOR[.PATCH]
    --out-dir <dir>                discover-linux: existing directory to write each sealed profile frame into
    --vc-lib <dir>                 import-windows: VC toolset lib/x64 directory
    --ucrt-lib <dir>               import-windows: SDK UCRT x64 library directory
    --um-lib <dir>                 import-windows: SDK UM x64 library directory
    --compiler <path>              import-windows: compiler identity to pin
    --linker <path>                import-windows: linker identity to pin
    --archiver <path>              import-windows: archiver identity to pin
    --assembler <path>             import-windows: assembler identity to pin
    --vs-root <dir>                discover-windows: Visual Studio installation
    --vswhere <path>               discover-windows: trusted vswhere.exe to run
    --instance <id|path>           discover-windows: vswhere instance to select
    --prerelease                   discover-windows: admit prerelease instances
    --sdk-root <dir>               discover-windows: Windows SDK root
    --arch <x64>                   discover-windows: host and target architecture
    --probe-crt                    discover-windows: run the four CRT probes
    --family <msvc|llvm>           Tool family (default msvc)
    --toolset-version <v>          Exact VC toolset version
    --sdk-version <v>              Exact Windows SDK version
    --crt-modes <list>             Comma list of md, mdd, mt, mtd (default all)
    --profile-id <id>              Profile id prefix (default linux-<dialect> or windows-msvc)
```

## typelisp tree

```text
Usage:
    typelisp tree [--manifest-path <typelisp.pkg>] [--target <target>] [--dependency-context normal|test] [--invert <selector>|--duplicates]

Summary:
    List the root package's direct dependencies in manifest order: alias,
    package, source, exact locked commit, and whether each is active, omitted
    (with the reason), or unresolved. Reads the manifest, typelisp.lock, and the
    package cache only; nothing is fetched, written, built, or run.

Options:
    --manifest-path <file>         Defaults to nearest typelisp.pkg upward
    --target <target>              linux-x86_64 or windows-x86_64 (default host)
    --dependency-context <normal|test>  Dependency context (default test)
    --invert <selector>            Show the edges that reach one dependency, by alias or package name
    --duplicates                   Show only sources shared by aliases and names with several sources
```

## typelisp help

```text
Usage:
    typelisp help [<command>|borrowing|modules|diagnostics|<code>]

Summary:
    Look up a command, SPEC topic, or diagnostic explanation.
```

## typelisp completions

```text
Usage:
    typelisp completions <bash|zsh|fish|powershell>

Summary:
    Generate a shell completion script.
```

## typelisp reference

```text
Usage:
    typelisp reference [markdown|man]

Summary:
    Print the command reference in Markdown (default) or man source.
```
