# Packages

This page describes package manifests, dependency resolution, lockfiles, and package builds.

## Creating a package

Run `typelisp new hello-app`, then
`typelisp run --manifest-path hello-app/typelisp.pkg`. The generated binary
prints `Hello, TypeLisp!`; `typelisp test --manifest-path
hello-app/typelisp.pkg` runs its included `answer-is-42` inline test. The
generated `.gitignore` keeps package build output out of version control.

Use `new [options] <destination>` to create a project in a new or empty
directory. Its parent must exist. The last path component supplies the package
name. Pass `--name <name>` to choose a different name, for example when the
destination contains spaces. Names accept ASCII letters, digits, hyphens and
underscores. The first character cannot be a hyphen, and Windows device names
such as `NUL` and `COM1` are reserved on both hosts.

```sh
typelisp new "projects/math tools" --name math-tools --lib --layout flat --readme --license 0BSD --ci github --dry-run
```

Destination paths use the host's separators and must round-trip through UTF-8
path events. On Linux, a backslash is part of the filename. Use `--name` when
the destination's final component is unsuitable as a package name.

Remove `--dry-run` to create the files. Use `init [options] <name>` or
`init [options] --name <name>` to add a project in the current directory.
Existing unrelated files and a regular `.gitignore` are preserved.

| Option | Generated project |
| --- | --- |
| `--lib` | Static library with a `lib.tl` entry. The default executable uses `main.tl`. |
| `--layout src\|flat` | Put the entry in `src/` (default) or beside `typelisp.pkg`. |
| `--lint-policy` | Add `(lint (rule redundant-begin deny))` to the manifest. Inspect its project origin with `typelisp config show --lint`. |
| `--no-tests` | Omit the sample inline test. |
| `--readme` | Write a README with the entry path and local project commands. |
| `--license 0BSD` | Add the Zero-Clause BSD license. Omit the option to leave licensing to the author. |
| `--ci github` | Add a GitHub Actions workflow for Linux and Windows. Each job builds the CLI from the toolchain checkout using the published seed, then runs check, test, fmt --check, lint --check and build. |
| `--dry-run` | Check for conflicts and list each file that would be written, in publication order. |
| `--message-format json` | Emit one NDJSON record per planned or published file and a final command status. |

Project creation works offline. Generated manifests inherit the usual build
settings, and the sample source uses the standard formatter and lint defaults.

Both commands check all planned paths before writing and create files
exclusively through retained directory handles. Before publishing the manifest,
the command verifies that each directory still names the one it opened. If creation
stops partway, change into the destination and run `typelisp init <name> --resume` with the original
template options. Add `--dry-run` first to inspect the missing files. Resume
reuses byte-identical template files and an existing regular `.gitignore`.
Check a preserved `.gitignore` if creation stopped while writing it.
If another file differs, inspect it and move it aside before retrying. This also
covers an interruption while a single file is being written.

## Cross-compilation

From Linux, build a Win64 console executable with
`typelisp build app.tl --target windows-x86_64 -o app.exe`.
From Windows, build a Linux x86-64 executable with
`typelisp build app.tl --target linux-x86_64 -o app`.
Use `typelisp build --manifest-path typelisp.pkg --target <target>` for packages.
Package libraries use the target's archive format (`.lib` for Win64 and
`.a` for Linux). Run the resulting executable on its target OS. After
copying an ELF executable from Windows to Linux, set its mode with
`chmod +x app` if needed.

Eligible closed builds, with or without `--debug`, use TypeLisp's assembler
and static linker.
They require no Clang, GNU `ld`, `lld-link`, MinGW, or Windows SDK. On
Windows, the ELF route accepts at most one archive. A package executable
can link one compiler-built dependency archive with source stdlib. A package
archive plus a separate prebuilt stdlib archive, or multiple package
archives, requires an external linker for Linux. Builds with native link
options also require a linker for the target.

Set `--sysroot <dir>` to require a valid bundle for the target under
`<dir>/lib/<triple>/`. Automatic discovery uses `TYPELISP_SYSROOT` if set,
or looks beside the compiler and one directory above. An automatic install
with only the host target falls back to stdlib source for a foreign target.
The compiler supplies the embedded source outside a checkout, with the usual
source import and stdlib root rules. A discovered target directory goes
through bundle validation. Set `--no-prebuilt-stdlib` or
`TYPELISP_SYSROOT=none` to select source explicitly. An explicit `--sysroot`
takes precedence over the environment.

## Package manifests

Local packages are described by a std-only S-expression manifest named
`typelisp.pkg`:

```lisp
(package
  (name "my-app")
  (version "0.1.0")
  (kind bin)
  (dependencies
    (math "../math")
    (lint (github "JoNil-Botta/typelisp-lint" (rev "0123456789abcdef0123456789abcdef01234567"))))
  (link
    (libraries "raylib")
    (search-paths "vendor/raylib/lib")
    (linux-libraries "GL" "m" "pthread" "dl" "rt" "X11")
    (windows-libraries "opengl32" "gdi32" "winmm" "shell32" "user32")))
```

`typelisp build [--manifest-path <typelisp.pkg>]` resolves `entry` relative
to the manifest directory and writes package artifacts under
`target/<profile>/`. The runtime side is a
target-specific executable or static archive. The compile-time side is the
build-host image `<name>.tlci`, beside the runtime artifact but independent of
its selected runtime target. `kind "bin"` builds the executable; `kind
"staticlib"` builds the archive. When both are omitted, `bin` is inferred from
`src/main.tl` and `staticlib` from `src/lib.tl`.

Package `build`, `run`, `check`, `test`, `lint`, and `doc` accept
`--profile dev|release`. `--release` is shorthand for `--profile release`.

| Profile | Default optimization | Debug info | Package and dependency artifacts |
| --- | --- | --- | --- |
| `dev` (default) | `0` | Off | `target/dev/` |
| `release` | `2` | Off | `target/release/` |

The package graph uses one target and one profile. The target defaults to the
host. Without a backend override, the compiler uses `sse2` or `scalar` for
size optimization. User cfgs and configured stdlib roots default to empty lists.
The selected profile controls the artifact directory for every dependency.
Local HTML documentation goes into `target/doc/`. Package `clean` removes
artifacts for both profiles.

### Build settings

```lisp
(package
  (name "my-app")
  (version "0.1.0")
  (target linux-x86_64)
  (cfg "logging")
  (stdlib-root "vendor/stdlib")
  (profile dev (opt-level 1) (debug true))
  (profile release (opt-level s) (backend-mode scalar))
  (target-settings windows-x86_64
    (cfg "win-console")
    (stdlib-root "vendor/windows-stdlib")))
```

| Field | Scope | Values |
| --- | --- | --- |
| `target` | Package | The symbol `linux-x86_64` or `windows-x86_64` |
| `opt-level` | `profile dev` or `profile release` | The integer `0`, `1`, or `2`, or the symbol `s` |
| `debug` | Profile | The symbol `true` or `false` |
| `backend-mode` | Profile | The symbol `scalar`, `sse2`, `avx2`, or `avx512` |
| `cfg` | Package or `target-settings <target>` | One or more non-empty cfg name strings |
| `stdlib-root` | Package or target settings | One or more non-empty directory strings |

A manifest can declare each field once per scope, each named profile once,
and each target settings section once. The compiler derives the platform cfgs
and `compiler-backtrace` from target and debug settings. These cfg names are
reserved in manifests. CLI and editor cfgs may repeat aliases of the selected
target. An alias of the other target is rejected after resolving target
precedence.

`--target` takes precedence over the root package's `target`. A dependency's
`target` is its default when built as a root. Each node in the graph applies
its own settings for the selected target and profile. An explicit `--opt-level`
(or `-Os`), `--backend-mode`, or `--debug` overrides the corresponding profile
setting on each node. `--debug` enables debug info.

Cfgs and stdlib roots are additive. The compiler keeps the first occurrence
in CLI, target-specific, then package-wide order. Relative manifest paths
resolve from the declaring manifest directory. Relative CLI paths resolve from
the invocation directory.

A `stdlib.<name>` import resolves to one source for the whole load, whatever
the importer and the import order. The order is the local stdlib tree, then
the configured roots, then `TYPELISP_STDLIB_ROOT`, then the embedded stdlib.
The local tree is `<root>/stdlib/`, where `<root>` is the entry file's
directory, or the directory holding the `stdlib/` tree the entry lies in. A
package build uses the invocation directory. A `stdlib/` directory in an
unrelated working directory is a last resort, used only for a module that
nothing else supplies. A module resolved to the embedded stdlib is read from
the embedded copy even when the working directory holds a file with the same
`stdlib/<name>.tl` spelling. The implicit prelude modules (`runtime`,
`core_macros`, `clone`, `comptime`) come only from a configured root or the
embedded stdlib. A local tree does not shadow them, except that checking one
of these files by name reads that file.

A static library archives code from its package source set. When one of its
runtime references uses a custom module outside that source set, the consuming
executable needs a linked definition for the referenced symbol. The `link`
section merges its common and platform-specific inputs in the native-link
order described below.

The compiler resolves package settings using the selected profile and graph
target. The effective target, backend, optimization level, stdlib roots,
cfgs, debug mode, and artifact profile are typed values. The resolver records
the supplying layer separately, including the first contributing layer for
each merged cfg or root. The language server uses this resolver for documents
under its workspace roots, with explicit editor target and cfg options taking
the same precedence as CLI options.

### Explain build configuration

Run `typelisp config show` from a package directory or any of its
subdirectories. It explains the settings that `typelisp build` would use.
Pass `--manifest-path <typelisp.pkg>` to select a package explicitly, or pass
a source file to explain a standalone source build. Build flags such as
`--release`, `--target` and `--opt-level` select the same settings as in
`build`. The command reads the selected manifest and its native link
declarations. Dependency fetching, source compilation and linking happen
when you run `build`.

Use `--verbose` to see overridden defaults, profile values superseded by
CLI flags and duplicate declarations dropped during merging. With
`--format json`, schema version 1 emits a document with `schema_version`,
`command`, `context` and an ordered `settings` array. Every record has a
`key`, a typed `value`, an `origin` layer and a human-readable `reason`.
List settings repeat their key for each contributed value and have an empty
array value when no entries are configured. With `--verbose` the document
also includes a `shadowed` array in the same record format. Stdlib roots are
shown as the paths the loader uses on this machine. Native tool rows identify
the selected target default, toolchain discovery or environment override.
The in-process Linux assembler has a `builtin` origin.
Both formats replace executable selections, configuration values taken from
the environment, credential-bearing URLs and raw linker arguments with
`<redacted>`. Unrelated environment variables are outside the configuration
input set.

### Explain lint configuration

Run `typelisp config show --lint` to see effective rule levels in registry order,
the baseline binding, and legacy `--check` enforcement. Use `--format json` for
the versioned lint settings document. A manifest-origin row includes the
declaring path relative to the owning package and a 1-based, end-exclusive span.

```lisp
(package
  (name "sample")
  (version "1")
  (lint (group style warn) (rule redundant-begin forbid)
        (baseline check "lint-debt.jsonl"))
  (profile release (lint (rule nested-let deny)))
  (target-settings windows-x86_64 (lint (rule nested-let warn))))
```

Project assignments apply first, then the selected profile, then the selected
target. Within each layer, a rule overrides its groups. Levels are `allow`,
`warn`, `deny`, and `forbid`. Lowering a forbidden rule is an error. The legacy
staged lint flags set a warning floor in the CLI layer. Package declarations
belong to the package that owns the source.

Use `(baseline disabled)` or `(baseline MODE "path")`, with mode `check`,
`ratchet`, or `generate`. Check reports stale entries and ratchet fails on
them. Both require an existing baseline. Generate selects canonical baseline
output. Relative paths bind to the directory of the declaring manifest.
`config show` leaves the baseline file untouched.

### Machine-local preferences

On Linux, use `$XDG_CONFIG_HOME/typelisp/config.json`. When
`XDG_CONFIG_HOME` is unset, empty or relative, use
`$HOME/.config/typelisp/config.json`. On Windows, use
`%APPDATA%/typelisp/config.json`. The file is optional. A present file must
be a JSON object with `"version": 1`. The other fields are optional.

```json
{
  "version": 1,
  "jobs": 4,
  "colour": "always",
  "verbosity": "quiet",
  "cache-dir": "cache"
}
```

| Key | Values and effect |
| --- | --- |
| `jobs` | Positive integer. Use `1` for an in-process serial dependency build. Higher values cap the number of concurrent dependency workers. By default a pass schedules every ready dependency. |
| `colour` | `never` (default) or `always`. Controls ANSI colour on human source diagnostic severity labels. |
| `verbosity` | `normal` (default) or `quiet`. Quiet builds suppress artifact status messages and still print errors. |
| `cache-dir` | Directory for commit-pinned package checkouts. Relative paths resolve from the user file. Each project has its own subdirectory. The default cache is `target/typelisp/cache/packages/v2` within the project. |
| `github-origin` | Where GitHub dependency fetches connect instead of `https://github.com`, such as a mirror: an `https` origin, or `http` to `127.0.0.1` or `[::1]` only, without a path. Locks and cache keys keep the canonical GitHub remote, and every fetched commit is still verified against its pin. Package manifests cannot set it. |

Keep target, profiles, cfgs and other code-affecting settings in
`typelisp.pkg`. The user file accepts only the keys listed above and its
version field. Explicit build flags retain precedence over project defaults.

GitHub `rev` pins must be full lowercase hexadecimal object IDs (40 digits for
SHA-1, or 64 for SHA-256). Use `tag` or `branch` for a named ref. Lock commits
use the same format. Dependencies are fetched natively over smart HTTPS; no
Git process runs. A fetch verifies every received object and checks out only
the pinned commit's tree into a private staging directory, which is published
into the package cache atomically or removed, so an interrupted fetch leaves no
cache entry. A killed fetch can leave its staging directory behind; the next
fetch into that cache removes it, and skips every directory whose fetch is
still running. Valid complete cache hits require no network access. Before reading package
inputs, TypeLisp checks the stored commit object and inventory against the
locked ID, then verifies the checkout's names, file contents, and Git mode
intent. Git line-ending or filter conversions that change committed bytes are
rejected.

Native fetch sends no credentials and reads no Git configuration. It does not
consult credential helpers or `.netrc`, so private repositories are not
supported: a remote that asks for authentication fails the fetch. It also
ignores `https_proxy` and `http.proxy`, does not apply `url.<base>.insteadOf`
rewrites, and does not follow redirects. To fetch through a proxy, from a
private network, or from a rewritten location, set `github-origin` to a mirror
that serves the repositories without authentication.

A fetch holds the pinned commit in memory and stops at these limits. The error
names the limit that was reached, and no setting raises them.

| Limit | Value |
| --- | --- |
| Pack size, as sent | 256 MiB |
| Objects in the pack | 131,072 |
| Unpacked objects, together | 512 MiB |
| One object | 100 MiB |
| Files and directories in the commit | 100,000 |
| Nested directories; length of a path | 128; 4,096 bytes |
| Tree data; path names | 64 MiB each |
| Refs a server lists | 65,536, or 8 MiB |
| Progress output and packet overhead | 1 MiB |
| Time for one fetch | 10 minutes |

Peak memory is about twice the pack, plus the unpacked objects, plus 6 KiB per
file: roughly 2 GiB for a commit near all of these limits. A branch or tag pin
asks the server only for refs that start with its name, and a `rev` pin asks a
protocol v2 server for none, so the number of refs in a repository rarely
matters.

Cache bookkeeping files are outside the inventory; an entry with any other
extra file, such as a `.git` directory left by an older compiler, fails
verification and is refetched (or reported under `--offline`). Additional
files under the root `target/` directory are derived outputs. Tracked files
there can serve as the manifest entry or as imported sources. The compiler
checks the path and blob of every source or include it loads from the fetched
checkout, including transitive imports. Only exact tracked file names qualify.
A nested `target/` elsewhere receives no exclusion. Version 1 and older alias-keyed checkouts are ignored. A corrupt entry is quarantined after a complete replacement is
fetched and verified. If the remote is unavailable, verification failure stops
the build and reports the corruption.

On Windows the cache, its proof files and the dependency build outputs use
extended-length paths, so they are not limited to `MAX_PATH`. Git for Windows
cannot check out into a staging directory whose full path is 247 or more UTF-16
units. A stage is the cache directory plus at most 27 units, so a build that needs
a checkout rejects a cache directory longer than 219 units before it creates any
cache directory or runs Git. With the default cache location that admits project
directories of up to 185 units. A deeper project can set a shorter `cache-dir`.

### Inspecting the package cache

`typelisp cache location` prints the effective versioned cache directory and the
selected manifest. Run it from the package directory or a subdirectory, or
supply `--manifest-path <path>`. The command uses the same project namespace
as builds when `cache-dir` is configured. The cache directory can be absent.

`typelisp cache status` also inspects the selected package's `typelisp.lock`
and lists all of its declared remote references in alias order, including
inactive references. It can run without a lockfile, a `target` directory, or
a buildable target. It lists published revision slots unreferenced by that lock
in cache path order. Staging and quarantine directories are excluded.

- `missing` means the locked slot could not be found. `partial` means an entry
  exists but lacks metadata or its completion marker.
- `inactive` means the locked slot is absent and the reference's targets
  exclude this host in every context; it is never fetched here and does not
  fail verify.
- `corrupt` means the metadata, marker, cached manifest, or entry type failed
  a check. `metadata-complete` means the v2 metadata identifies the locked
  slot and contains a well-formed inventory digest, the v2 completion marker
  matches, and a regular cached manifest was observed.
- `unreferenced` identifies an orphan directory. `unavailable` indicates a
  failed observation, such as an inaccessible directory or a disappearing
  entry during the scan.

Sizes count regular-file bytes, including metadata, repository internals and
derived outputs. Link and special nodes contribute no bytes. Status reports
unverified integrity for every entry.

`typelisp cache verify` checks each lock reference against its locked Git
commit and checkout inventory using the same source validator as a build.
It reads and hashes tracked files and rejects extra inputs. Root cache proof
files and `.git` are outside the source inventory. Generated files under the
root `target/` directory are allowed, and tracked files there still have to
match the commit. Orphan entries are listed with unverified integrity. Verify
reports unavailable if the published directory changes during the check.
Size is best effort and can be unavailable for a verified checkout.

Location, status and verify run without invoking Git, accessing the network,
acquiring a writer lock, creating directories, repairing entries, or changing
files.
They accept `--message-format <human|json>`. JSON uses the schema-1
[CLI event stream](cli-events.md). Unavailable observations, inventory or lock
errors, missing or non-regular selected manifests, and invalid arguments yield
a nonzero exit. Status can report ordinary missing, partial and corrupt cache
states successfully. Verify reports all selected failures before exiting
nonzero, and succeeds with no locked references when the inventory is readable.
Run `typelisp cache --help` for the supported commands and options. The CLI
rejects unknown commands or options, positional arguments, missing or duplicate
option values, and unsupported message formats.

### Pruning the package cache

`typelisp cache prune` lists cache slots that no row of the selected
package's `typelisp.lock` references. Every declared row protects its slot,
including rows for other targets, tests or inactive dependencies. Without
`--apply` the command only reads, and repeated runs print the same sorted
`candidate` rows. Nothing is pruned implicitly: builds, fetches and queries
never prune.

`typelisp cache prune --apply` holds the package-lock writer lock, rereads the
lock, and takes the cache namespace lock `prune.lock` in the cache directory.
It then recomputes the candidates, so an earlier dry run authorizes nothing.
Each candidate is checked again under its slot lock. An entry that a lock row
now references is reported as `skipped ... referenced`, and one that changed
is reported as `skipped ... changed`. A pruned entry is renamed in place to
`<slot>.pruned.<token>` and reported as `pruned <slot> <token>`.

Builds pin each cache entry they use through `<slot>.lease` next to the slot.
The pin is taken before the entry is looked up or published and lasts until
the build process exits, so it covers compiler, TLCI and native-input reads.
Dependency workers pin the entries they receive. On Linux, child processes
inherit the pin and keep it after their parent exits. Prune never waits for a
pin: a pinned entry is reported as `skipped ... in-use`. A build that starts
while prune moves its entry waits for the move and then fetches the entry
again. Lease and slot lock files are coordination files and are never
deleted, including by purge.

`typelisp cache restore <token>` verifies the quarantined entry against its
own metadata and slot, then renames it back. It refuses to replace an
occupied slot. `typelisp cache purge <token>` deletes only the recorded
quarantined tree, without following links. Each prune writes a journal record
under `prune/<token>/` in the cache directory before it moves anything. The
record names the slot and token, never a remote URL. If a prune, restore or
purge is interrupted, the next command that takes the namespace lock completes
or rolls back the recorded step. Records are the only proof of ownership: age
and modification times are never used. None of these commands contacts a
remote.

To enable Bash completion for these commands, run
`source scripts/typelisp-cache-completion.sh` from the repository checkout.

Normal TypeLisp package dependencies belong to executable roots. A `staticlib`
must be free of normal dependencies: if it declares one, validation stops at
the first such alias before resolving a local path or fetching a Git source.
Move that dependency into the consuming `bin` manifest, combine the libraries,
or use `(link ...)` when the input is a native library rather than a TypeLisp
package. The compiler-owned standard library is not a package dependency.

### Test-only and target-specific dependencies

A dependency source may carry a `(context test)` qualifier, a
`(targets ...)` qualifier naming `linux-x86_64` or `windows-x86_64`, or both:

```lisp
(dependencies
  (core "../core")
  (test-kit (github "owner/test-kit" (rev "0123...")) (context test))
  (linux-io "../linux-io" (targets linux-x86_64))
  (windows-test "../windows-test" (context test) (targets windows-x86_64)))
```

Leave both out for a normal dependency on every target; spelling
`(context normal)` or naming both targets is rejected. The target is the
TypeLisp target selected by `--target` or the manifest, not the host. The
`dev` profile and `cfg test` never activate a dependency.

Every command first selects the dependencies active for its target and phase.
An inactive dependency is never resolved, fetched, built, or linked, so its
path may be absent:

| Phase | Active dependencies |
| --- | --- |
| `build`/`run` emission, archives, public `tli`/`tlci`, link, freshness; plain `doc` | normal |
| `test`, `test --check`, `doc --test`, inline tests and doctests in `build`, `check` and `lint`, `lint` dead-code analysis and sources only `cfg test` code reaches, editor checks of files other than the entry | normal and test-only |
| entry checking in `check` and `test`; `lint` of sources the entry reaches without `cfg test`; editor checks of the entry | normal |

Import a test-only dependency from test material under `cfg test`, for example
`(cfg test (import test-kit.src.lib as kit))`. A production entry that imports
it fails to resolve the alias. A `staticlib` may declare test-only
dependencies for its own `test`, `check`, and `build` validation. When an
application acquires that library, its test-only declarations are ignored and
its inline tests are validated only when the library is itself the root.

`typelisp.lock` (version 2) records every declared remote dependency with its
`context` and `targets`, so one lock serves every command and target. An
inactive dependency is never fetched or checked out: its entry keeps its
recorded commit, or a `rev` pin's commit, or a tag or branch resolved with
the remote's ref listing. `--locked` requires an exact entry for every declared
remote dependency before any cache or fetch work. Run `--update-lock` once to replace
a version 1 lockfile.

Every package command (`build`, `run`, `check`, `test`, `doc`, `lint`,
`config show`, and `fetch`) takes one package policy and hands it unchanged to
its workers:

| Flag | Lock | Network | Package cache |
| --- | --- | --- | --- |
| (none) | read and maintained | online | fetched and repaired as needed |
| `--locked` | complete, never rewritten | online; may fetch a locked commit | fetched and repaired as needed |
| `--offline` | maintained only when every row is provable locally | no fetch or ref listing | verified existing entries only |
| `--frozen` | as `--locked` | as `--offline` | nothing created, repaired, or moved |
| `--update-lock` | regenerated | online | fetched as needed |

`--offline` accepts a `rev` pin, or a tag or branch with a matching lock entry,
and combines with `--update-lock` only when every pin is a `rev`. A missing or
corrupt cache entry fails offline, naming the alias, commit, and cache path,
without the remote URL. Contradictory or repeated flags fail before any I/O.

`typelisp fetch [--manifest-path <file>] [--target <target>]
[--dependency-context normal|test]` resolves the active remote dependencies
(default context `test`), publishes their verified sources, and maintains the
lock, without compiling anything. After it, `--frozen` and `--offline`
commands for that target need no network:

```sh
typelisp fetch --locked
typelisp test --frozen
```

`typelisp tree [--manifest-path <file>] [--target <target>]
[--dependency-context normal|test] [--invert <selector>|--duplicates]` lists
the root package's direct dependencies in manifest order (default context
`test`). The root owns every normal dependency, so the graph is one level deep.
Each line names the alias, the package (`?` until its manifest is read), the
declared source, the locked commit, and a status:

```text
app 1 (target linux-x86_64, dependency context normal)
  util -> util 0.2.0 (path "../util")  active
  zcore -> pin_dep 1 (git "https://github.com/a/core.git" rev "0123...") locked 0123...  active
  later -> ? (git "https://github.com/a/core.git" tag "v1")  unresolved: no typelisp.lock row
  kit -> ? (path "../kit")  omitted: test-only, inactive in dependency context normal
```

`active` dependencies have a readable manifest. `omitted` dependencies are
inactive for the selected target or context, and their checkout is never
opened. `unresolved` dependencies are active but have no `typelisp.pkg`, no
`typelisp.lock` (or no matching row), or no package cache entry for the locked
commit. `tree` reads only the manifest, the lock, and the package cache: it
never fetches, writes the lock, builds, or runs anything, so run `fetch` to
resolve an unresolved remote. An invalid lock or root manifest fails with no
output; an invalid dependency manifest prints its diagnostic, marks the line
`unresolved: invalid typelisp.pkg`, and exits 1.

`--duplicates` keeps the lines that share one source with another alias, that
provide a package name another source also provides, or that pin the same
remote differently, each naming the first such alias in manifest order.
`--invert <selector>` prints one source and the root's edges to it. The
selector is an alias first, then a package name; a package name that several
sources provide is ambiguous and the error lists their aliases. An unknown
selector lists the declared aliases.

`typelisp metadata [--manifest-path <file>] [--target <target>]
[--profile <name>|--release] [--cfg <name>]...` prints one JSON document on
stdout for tools, and nothing else; diagnostics go to stderr. It runs `tree`'s
dependency query in the `test` context, so it reads the same manifest, lock and
package cache and never fetches, writes, builds or links. Paths are absolute;
equivalent invocations, from any subdirectory, print the same bytes. Remote
credentials and private cache components are redacted as in the event stream.
`schema_version` is `1` and, like the other JSON documents, follows the
compiler until language 1.0: a field change bumps it, and no older shape is
kept. Top-level fields:

- `target`: the effective target. `root`: the root package's id, `"root"`.
- `config`: the effective `target`, `profile`, `opt-level`, `backend-mode`,
  `debug`, `cfg` and `stdlib-root`, each `{key, value, origin, reason}` exactly
  as `config show --format json` reports it.
- `packages`: the root, then each source the edges reach in manifest order.
  `id` is `path:<directory>/` for a local source, `git:<remote>@<commit>` for
  a locked remote (or its `rev` pin, or `#<pin-kind>=<value>` while unlocked),
  and `invalid:<alias>` for a source that does not parse; aliases of one source
  share one package and distinct commits stay distinct. `remote` and `commit`
  are the declared remote and exact locked commit (`null` for a path).
  `availability` is `available`, `inactive` (only omitted edges reach it; it is
  never opened), or the edge's `unresolved: ...` reason. `manifest`, `name` and
  `version` are `null` unless the manifest was read. `targets` holds the one
  implicit target per package, `{id, kind, artifacts}`, whose `runtime`, `tli`
  and `tlci` are the paths a build of the selected profile and target would
  write; they need not exist.
- `edges`: each declared dependency in manifest order: `id` (`root/<alias>`),
  `from`, `to` (a package id), `alias`, `declared` (the source as written),
  `test_only`, `normal` and `test` (`{active, reason}` for that context), and
  `status` as `tree` prints it.
- `native_link`: the production link plan in the build's order: the root
  manifest's `(link ...)` inputs, then each normal dependency's static archive
  and native inputs for the target. `entries` are `{kind, value, declared_by}`
  with the same values as the built binary's `.runtime-inputs`
  `native-link`/`native-link-value`/`native-link-declared-by` fields, and
  `linker_args` is the native linker's argument list, including the Linux
  `--start-group`/`--end-group` boundary. Test-only dependencies never appear.
  `scope` is `"manifest"`: a source's `extern` link metadata needs a compile
  and is not included. `complete` is false when a normal dependency is
  unresolved, so the plan lacks its inputs.

A missing or invalid root manifest, lock or dependency manifest fails with its
diagnostic and no document. A consumer checks the version and the references:

```sh
typelisp metadata > meta.json
jq -e '.schema_version == 1
  and ([.packages[].id] as $ids | all(.edges[]; .to as $to | $ids | index($to)))' meta.json
jq -r '.native_link.entries[] | "\(.kind) \(.value)"' meta.json
```

Macro-free packages use a metadata-only image. Macro-defining packages include
one deterministic registration-table record per package-owned macro. Supported
expression/value transformer bodies compile into native template (nested calls,
literals, plain symbols, unquoted operands, and unquote-splicing), literal,
computed-if, and fold entries; supported let-rooted bodies evaluate computed
binding inits through host session locals and emit compiled template, bracket,
borrow, array, match, and let declarations the same way. Unsupported bodies
retain explicit registration shells for interpreted fallback. For example,
after building the manifest above in the default profile, inspect its
compile-time interface with:

```text
typelisp inspect target/dev/my-app.tlci
```

The command validates and renders the image header, sections, package metadata,
source binding, and frontend-surface inventory. It does not execute image code.

Package builds discover dependency images from the executable root's direct
dependency set and retain their admission state in a job-owned registry.
Container integrity, package name/version, and the exact package-owned source
set are checked before native use. A code-bearing image must also match the
compiler's build-host platform and callback ABI, and every named host import
must resolve before the loader maps it. The producer-compiler identity participates in the stable image
key; exact identity with the running compiler is additionally required before
hydrating compiler-internal frontend payloads. Native callback catalogs remain
governed by their format, source, host, and callback-schema checks.

Ordinary source resolution still decides which macro declaration is visible,
including aliases and shadowing, before a catalog can affect execution. The
resolved declaration's physical defining source selects its owning dependency
catalog. Metadata-only images are portable trusted zero-entry catalogs: they
are admitted without executable mappings, fixups, imports, or registrations.
Code-bearing mappings are writable only while the loader applies fixups and
binds imports; rodata is then read-only and code is read/execute. The registry
owns the mapping and its indexed entries for the compiler job's lifetime.

A resolved native entry is a lifetime-bound capability containing its registry
handle, slot, package/image key, registry generation, and mapped-entry
generation. The compiler revalidates the complete capability immediately before
dispatch. `Expr` transformers consume the already checked direct operands;
`Module` and `Decls` transformers consume the exact bound environment. A
status-0 call that returns a result commits exactly one host-owned handle
through the ordinary transactional expansion path, while any nonzero status
discards the session without partially inserting generated syntax. A status-0
no-result call commits nothing and follows the shell policy below. Native
dispatch failures name the package and version, image path, and macro identity.

A first status-0 native no-result outcome marks that entry as a shell for its
current mapping generation and reuses the prepared operands for deterministic
source CTFE. Known shells, uncataloged identities, metadata-only catalogs, and
missing, stale, malformed, wrong-platform, unsupported, or otherwise
unavailable images never enter mapped code and follow the same source policy.
If package source no longer matches an image, admission records a stale,
zero-map replacement generation and invalidates capabilities from the old
mapping. Rebuilding the image admits a new generation and restores native
execution; an unchanged exact key is then reused within that generation.

The image content hash and exact-source binding are deterministic integrity and
rebuild identities. They establish that a local/source-built artifact matches
the resolved source, but they are not cryptographic signatures or proof of a
publisher's identity. A future distributed or prebuilt-package authenticity
scheme therefore remains a separate trust layer.

Runtime outputs and the host comptime image have independent freshness. A
second identical build reports each as `Fresh`, preserves the assembly,
object, runtime artifact, and `.tlci` bytes and modification times, and does
not rerun assembly, archiving, or linking. Every package-owned source
path and byte participates in the `.tlci` source binding, so any source
add/remove/edit updates that image even when its native runtime assembly is
unchanged. A comptime-only edit may therefore build only `.tlci`; a runtime
source edit normally builds both sides. Conversely, a runtime target, profile,
optimization/debug setting, link input, dependency archive, or native-tool
identity change builds the affected runtime side while preserving byte-identical
host `.tlci` output. Backend settings also affect `.tlci` when they change its
compile-time metadata or code.

The adjacent `<runtime-artifact>.runtime-inputs` file binds retained runtime
outputs to all material codegen, assembler, archiver, linker, compiler, tool,
and dependency inputs and is managed as package build state. Linux assembly
records the in-process assembler route and compiler producer identity.
The two freshness decisions are independent, but every changed side is staged and committed in
one transaction. A failure before commit leaves the previous pair untouched;
a commit failure attempts to restore every previous component in reverse
order. If a filesystem error prevents a restore, the build still exits nonzero
with the original commit error first, then reports the rollback error and the
retained private `.tN` staging directory. Its affected `.previous` files are
the recovery copies: inspect and restore them to the reported final paths
before removing that directory. General failure cleanup does not delete those
copies, including when cleanup is repeated. `typelisp clean` removes the
runtime sidecar with the runtime artifact.

Self-host bootstrap builds the compiler's exact embedded stdlib source set into
a source-bound `stdlib.tlci`, embeds it in the next compiler stage, and validates
all registered macro identities through the production loader. A bootstrapped
compiler exposes that payload as `typelisp inspect embedded:stdlib.tlci`.
Published compilers use that trusted catalog, and trusted dependency catalogs,
by default on Linux and Windows.
Macro expansion maps the image once per expansion pass and checks each stdlib
macro whose source has exact embedded provenance against the native catalog. A
byte-identical checked-in source root may retain that provenance; any modified,
unavailable, or otherwise untrusted source stays on deterministic CTFE.

A cataloged macro with a compiled entry dispatches natively and commits the
transformer's result directly. Uncataloged identities and registration shells
fall back to CTFE. Compile-profile counters report catalog hits, misses, load
failures, native dispatches, native result kinds, and interpreted fallbacks
separately. The two-host profile differential compiles the same corpus through
trusted native and forced-source routes and requires byte-identical assembly
and equivalent diagnostics; the sustained batch gate also crosses repeated
pool reset and image release/remap cycles.
`typelisp run [--manifest-path <typelisp.pkg>]` uses the same package
resolution and build profile rules, then executes `bin` package artifacts;
runtime arguments are passed after `--`.

TypeLisp writes GNU `.a` archives on Linux and Microsoft COFF `.lib`
archives on Windows. The in-process assemblers provide the object bytes and
their defined external symbols. The archive writer preserves module order and
uses logical member names derived from package and module identities. The GNU
index follows member order and each member's export order. The Microsoft
library adds a second index sorted by symbol bytes, with ties in first-index
order. Ordinary members use zero timestamps, user IDs and group IDs and
fixed member modes. The Microsoft long-name member uses blank metadata.

The package freshness record includes the target, archive profile version,
in-process assembler route, and a digest of the published archive bytes. The
digest covers logical member identities, object bytes, and export indexes.
The producer identity, manifest and source inputs govern when those bytes
are regenerated. A failed render or staged write preserves the previous
generation. Builds for the same package profile share a persistent lock
beside the output directory, such as `target/dev.typelisp-artifact.lock`.
Linux, COFF, and interface-only builds hold it from freshness checking
through publication and stage cleanup. `typelisp clean` takes the same lock
while removing the profile outputs. Contenders wait with normal cancellation
delivery. The host releases the advisory lock when its owner exits, and the
lock file stays in place for subsequent operations.

The archive publisher keeps backups of the previous archive, assembly,
interface, macro sidecar and fingerprint until the final cancellation check.
During the transaction, Linux defers SIGINT and SIGTERM with default
dispositions when the CLI thread did not already block them. Windows defers
Ctrl+C and Ctrl+Break on attached consoles. Cancellation stays deferred
through stage cleanup. Handled Windows console cancellation exits
with status 130. A cancellation observed at the final check triggers
rollback and stage cleanup. If restoration fails, the diagnostic identifies
the retained backups. An interruption before the transaction can leave staged
files while preserving the previous generation. A cancellation that arrives
after the check can end the command with the new generation already installed.
If stage cleanup fails after commit, the build reports the failed path and
leaves the new generation installed.
Dependency workers use the same publication path. Stopping only the scheduler
does not signal its workers.

Forced termination (such as SIGKILL or Windows `TerminateProcess`) and power
loss bypass graceful cancellation. They can leave a partial output set and a
private `.tN` stage containing `.previous` backups. A subsequent build checks
the public files for freshness. Abandoned stages remain available for manual
recovery. The dependency lockfile and sysroot publication contracts are
described separately below.

Owned archives require no external archiver. The archive producer uses the
in-process assemblers on both hosts. `TYPELISP_WINDOWS_LIB` remains a
native-tool configuration reporting setting. Changing it leaves owned
archive production and freshness unchanged.

Explicit native archives, including C-wrapper libraries, pass through to the
final linker in manifest order. A Windows executable with a declared native
library, search path, or linker argument uses the configured external linker.
With JSON build output, the `link-plan` event names the external-selection
reason and the `native-tool` event records the linker and its status.

The package path in [#7395](https://github.com/JoNil-Botta/typelisp/issues/7395)
was proposed for the interim IR-to-object backend, retired in
[#10193](https://github.com/JoNil-Botta/typelisp/pull/10193).

The in-process assemblers provide ordered export summaries to the archive
writer. This handoff superseded the direct `CompilerObjectImage` adapter
proposed in [#7480](https://github.com/JoNil-Botta/typelisp/issues/7480).
On a fresh build the compiler checks the recorded member names and their
order against the published archive. A missing or mismatched inventory
triggers a rebuild.

The stdlib sysroot builder checks the staged interface and archive before
publishing the target directory. Publishers serialize per output target.
New directories install in one rename, and hosts with directory exchange
can replace an existing pair in one operation. The portable replacement
path restores both previous files if publication fails.

Dependencies may be local paths or git/GitHub pins (`rev`, `tag`, or
`branch`). Remote pins resolve through `typelisp.lock` — a deterministic
S-expression lockfile recording alias, normalized URL, pin, activation, and exact commit —
and a content-keyed package cache under `target/typelisp/cache/`. `--locked`
requires matching lock entries and never rewrites the lockfile; `--update-lock`
intentionally refreshes remote pins and commits only changed canonical bytes.
The executable root owns every lock entry;
a fetched or local library's own lockfile is never consulted.

Fetched packages are confined to their locked cache checkout. TypeLisp carries
the remote provenance after resolution rewrites a dependency to a local cache
path, checks the manifest and entry without following links, and rejects any
package-controlled symbolic link, Windows junction/reparse point, or other
special node before compilation or root-package consumption. The diagnostic
names the package, field, requested path, and allowed checkout root. This
physical boundary applies only to fetched packages; local root and path
dependencies keep their existing relative, absolute, and symlink behavior.

Package edits publish one generation of `typelisp.pkg` and the optional
`typelisp.lock`. The package reader recovers outstanding edits under the
crash-released `target/typelisp/locks/package-lock.writer-lock` guard. A
reader in a pristine package can capture its inputs without creating build
artifacts if the guard and private ownership marker are still absent after the last file read. Dependency resolution binds the exact manifest and lock bytes
before fetching. The dependency worker receives those bytes over stdin.
Compilation and network access take place after guard release.

A writer reacquires the guard, recovers an interrupted transaction, and
compares both current files with its proposal and original snapshot. An
identical winner is reused. After a conflict, rerun the command against the current files. Byte-identical documents keep their
modification times. A lock-only update flushes, rereads and reparses the stage
before its single atomic replacement.

For a manifest edit, a claim beside the guard reserves a private
`.typelisp-package-edit` directory on the package filesystem. A pre-existing
unclaimed directory blocks publication. An ownership marker inside the reserved area lets readers recover even after derived files under `target/` have been cleared. The writer stages the old and new
images, including lock absence, then publishes their versioned SHA-256 journal
by atomic rename. A reader after process termination discards a partial
preparation before journal publication or completes the published edit. It
checks both destinations against the recorded generations before replay.
Unrelated destination bytes or damaged journal data produce a diagnostic and
preserve the evidence. Restore the expected bytes before retrying recovery.
Only the four fixed image names, ownership marker, replacement stage and journal belong to the
transaction. Journal data never supplies a pathname.

These guarantees cover cooperating processes and process termination on Linux
and Windows. Editors outside the protocol can observe the individual renames.
An external edit that races the final comparison and OS replacement requires
coordination by the editor. The filesystem flushes staged files. Directory entries have no
sudden-power-loss durability guarantee.

Every dependency package must be a static library without normal
dependencies. The graph is therefore exactly one level deep, with every
normal edge and remote pin visible in the executable root manifest. Direct libraries may build
concurrently where the host supports it. A package build holds its libraries' profile artifacts
through catalog admission and linking. Inside a package build, an import
whose leading segment is a dependency alias, such as `(import math.src.lib)`,
resolves from that dependency root.

The optional `(link ...)` section declares native link inputs per target and is
not a TypeLisp package edge, so it is valid in a `staticlib` manifest. A
wrapper library's section states what its consumers need: an executable that
depends on it links with the wrapper's all-target inputs and its inputs for the
executable's target, so the executable's manifest does not repeat them. The
wrapper's relative search paths resolve against its own manifest. A fetched
wrapper's declared search paths must name committed directories outside the
root `target/` and cache bookkeeping. In all three fetched library lists, use
plain names such as `raylib`, `stdc++` or `kernel32`. Libraries and search
paths requested by several packages link once, raw arguments stay with each
package, and on Linux the dependency section is one linker group, so vendored
archives may reference each other. A missing native library is reported with
the manifest field that requested it, and the runtime-inputs sidecar records
who declared each link input. On Linux any non-empty active link input
switches the package from the freestanding static link to the internal
dynamic link: a dynamic executable linked against the C runtime of the
toolchain profile sealed from the C driver (`TYPELISP_LINUX_CC`, `CC` or
`cc`), which only answers the profile's probes. Libraries are found on the
declared search paths, then on `LIBRARY_PATH` as it was when the build
started, then on the driver's library directories; a library that is a GNU
linker script finds the files and `-l` libraries it names the same way. A
raw link argument must name an object, archive or shared object file. An
interrupted build stops the driver probe that is running.

Test/dev-only and target-specific dependency contexts are future syntax. If
added, library test dependencies must remain isolated from normal archives,
TLCI images, locks, and consumer graphs, and dependency eligibility must be
checked for each consuming target. Future `tree` and metadata commands must
show only direct normal root edges and reject deeper edges as invalid input.
Registry support, semantic-version solving, and workspaces are deferred by
design: the model is deterministic zero-dependency builds through the host
`git` CLI plus checked-in root-lock replay. See [SPEC.md §4.6](../SPEC.md) for
the full contract.

Package source discovery walks `.tl` files below the manifest directory,
skipping build/VCS state, nested package roots, and `tests` directories
(reserved for `typelisp test` integration discovery and fixture corpora). Names
spelled exactly like a lock stage sibling (`typelisp.lock.stage.<pid>.<n>.<n>`)
are never package content at any depth, and an entry removed between the
directory listing and its inspection is skipped rather than failing the scan;
every other inspection failure still fails it.
Package `check`/`build` validate the entry's reachable import closure;
package `lint` checks every discovered source.
Package `test` validates the same production entry closure before checking or
running its inline/integration harnesses, including zero-test runs and selectors
that match no tests. `test --list` skips this production preflight. Disconnected
production modules without inline tests remain outside that closure.

### Environment inputs

An invocation captures its working directory and stdlib fallback when it
reads its compiler options. Manifest paths resolve from the declaring
manifest directory. CLI paths and a relative stdlib fallback resolve from
the captured working directory.

Package builds select their external tools before dispatching dependency
work. Linux assembly runs inside the compiler. Serial builds and dependency workers use those same bindings
for artifact fingerprinting and execution. Workers receive the effective
package metadata and the digest of the manifest source the parent parsed.

In the resolver API, `ResolvedCompilerConfig.values.stdlib-roots` holds the
ordered logical roots and `stdlib-bindings` holds their paths on the current
host. Both vectors use the order of `origins.stdlib-roots`. A package resolves
logical names relative to its manifest. Source commands use the invocation
directory. When a root is on another drive, its logical name starts with
`./volume-N/` and contains the path within that drive. The first external
volume is numbered zero in search order. Drive letters stay in the bindings.
Loaders and configuration renderers that display a local file path
should use the binding at the same index.

`CliCompileOptions.paths` owns the TLI sysroot and extra TLI paths.
`compiler-invocation-origin` identifies the selection for a host setting,
and `native_tool_config_core.SourceToolBindings.origins` identifies the native
tool selections. `paths.native-tools` binds the Git executable and both target
toolchains before compilation. Worker transport also preserves the per-tool
environment supplied by MSVC discovery. The artifact fingerprint stores SHA-256
digests of the selected native environment inputs and tool overrides. The
subprocess inherits other environment variables normally. A captured empty value
stays empty. A selected variable absent at dispatch is removed from the
subprocess environment even if an intervening launcher supplied it.
`paths.executable` selects the worker launcher. `paths.sysroot.image-path`
locates the compiler image. Workers and source fallbacks share the package
metadata acquired for a command. A doctest or dependency-build worker receives
the bytes of admitted dependency manifests on stdin. Fetched-library doctest
discovery and extraction scan source bytes checked against the checkout
inventory. Native and doctest workers receive the resolved scalar and list
origins with the logical roots.
`build-package-emit` takes the complete `ResolvedCompilerConfig`.
`resolved-compiler-origin-reason` borrows an origin for display.
The resolver records debug mode per invocation. The compiler job carries it
into lowering, optimizer span handling, backend emission, and native linking.
Pass dumps, tracing, and IR verification use the active compilation's
diagnostic settings and restore the enclosing settings when the job ends.
A lock transaction receives the test controls captured by its submitting
command. The relative release-file path is bound to the invocation directory.

| Environment input | Use |
| --- | --- |
| `TYPELISP_STDLIB_ROOT` | Last configured stdlib search root, after invocation and manifest roots. The entry's local `stdlib/` tree still comes first, and the embedded stdlib after it. |
| `TYPELISP_SYSROOT` | Automatic prebuilt stdlib location. A missing foreign target uses source. `none` disables discovery unless the invocation explicitly selects a sysroot. |
| `TYPELISP_REMAP_PATH_PREFIX` | A `FROM=TO` mapping for emitted debug paths when debug information is enabled. |
| `TYPELISP_LAZY_IMPORTS`, `TYPELISP_LAZY_DOTTED_IMPORTS` | Loader execution policy. `0`, `false`, or `off` disables lazy imports. |
| `TYPELISP_BACKEND_CODE_MODEL` | Code model for emitted native artifacts. |
| `TYPELISP_LINUX_CC`, `CC`, `TYPELISP_WINDOWS_LINK`, `TYPELISP_WINDOWS_LIB` | Host tool bindings. Native tools also inherit OS search paths and toolchain environment. |
| `PATH`, `LIB`, `LIBPATH`, `LIBRARY_PATH`, `LD_LIBRARY_PATH`, `COMPILER_PATH`, `GCC_EXEC_PREFIX`, `SDKROOT` | Native tool search and execution inputs recorded in package artifact fingerprints. |
| `TYPELISP_DOC_OPEN_PROGRAM`, `DISPLAY`, `WAYLAND_DISPLAY`, `SESSIONNAME`, `WT_SESSION` | Documentation viewer and graphical session detection. |
| `XDG_CONFIG_HOME`, `HOME`, `APPDATA` | Machine-local preference file discovery on the host. |
| `TMPDIR`, `TEMP`, `TMP` | Machine-local temporary directories. |
| `TYPELISP_DEPENDENCY_TLCI_VERIFY`, `TYPELISP_DEPENDENCY_TLCI_FORCE_SOURCE` | Dependency verification controls in builds that enable that instrumentation. |
| `TYPELISP_PACKAGE_LOCK_TEST_FAULT`, `TYPELISP_PACKAGE_LOCK_TEST_PAUSE`, `TYPELISP_PACKAGE_LOCK_TEST_RELEASE_FILE` | Package-lock test controls. |

Environment inputs cannot replace the selected target, profile, backend,
optimization level, debug mode, cfgs, or declared roots. A stdlib fallback is
searched when earlier providers do not supply the module. The `--locked`
policy requires the dependency pins already recorded in `typelisp.lock`.
