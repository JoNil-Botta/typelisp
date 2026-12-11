# Machine-readable CLI events

Pass `--message-format json` to `build`, `check`, `compile`, `doc`, `lint`,
`run`, `test`, `new`, `init`, `clean`, `cache`, `expand`, `inspect`, or `explain` with the command's usual arguments. Add the option
among the command's options. The default format is `human`, which can also be
selected explicitly. Lint's `--format` continues to select the human renderer.

Use `--message-format json-telemetry` with `build`, `check`, or `compile` to
include compiler timings and cache observations in the same NDJSON stream.

JSON mode reserves stdout for UTF-8 NDJSON. Each line is one JSON object with
`schema_version: 1` and a string `kind`. Stderr can carry human progress or
external tool output. Keep the two descriptors separate. Drain stdout as the
command runs. A stream ending without `command-status` is incomplete. If the
event destination fails, the CLI returns nonzero and reports the write failure
on stderr when possible.

In `test` JSON mode, human progress goes to stderr, and test programs' streams
go to stderr under `--show-output`. Each result record carries the complete
captured streams.

In `run` JSON mode, both of the child program's output streams go directly to
stderr. The child inherits stdin and its exit code becomes the command's exit
code when the event stream succeeds. Use `--` before program arguments in a
package run. A source run also passes through the first argument it does not
recognize as a tool option and every argument after it.

Before the TypeLisp language 1.0 tag, every event reports schema version 1.
Fields and semantics may change incompatibly during that period. Match the
consumer to the compiler it invokes. The language 1.0 release must decide
whether to freeze or replace schema 1 and document when subsequent changes
require a schema version increment.

## Records

- **`diagnostic`** carries `severity`, `code`, `category`, `message`, `primary`,
  `secondary`, `help`, `notes`, `fixes`, and `phase`. A secondary entry carries a
  `span`, a nullable `label` and a nullable `macro_name`. Macro invocation
  frames are in outer-to-inner order. The primary span carries the origin of
  the diagnosed text. Each fix carries a title, applicability and ordered
  edits. Each edit has its own span and replacement. An empty secondary or
  edit path inherits the primary path before serialization. The phase can
  be null when the producer has no separate phase value.
  A `lint` diagnostic under an active lint baseline also carries `baseline`:
  `new`, or `recorded` for debt the baseline records. `check` and `build`
  omit recorded debt, so their lint diagnostics are all `new`; stale
  baseline rows appear only in `lint`'s text summary.
- **`diagnostic-summary`** follows the diagnostics of a compiled root whose
  error budget left something unreported. The budget applies once to the
  root's parse and type errors in source order, so the reported errors are
  the first `budget` errors of the file. The record carries `code` (`E0900`),
  `phase` (`parse` or `typecheck`), `reported_errors`, `budget`, `truncated`,
  and `suppressed_declarations`. Parsing emits a `parse` summary when it
  stops at the error limit with forms left to read, with `truncated` true and
  zero `suppressed_declarations`; it stops before counting the remaining
  forms, so a `parse` summary omits `unchecked_declarations`. Otherwise a
  `typecheck` summary carries `unchecked_declarations`: the declarations type
  checking did not reach, plus one for each later error left out. A root
  with exactly `budget` errors ends with a summary when declarations after
  them were left unchecked, even clean ones, and without one when nothing
  was left out.
- **`command-error`** carries a message for a CLI or tool failure without a
  source diagnostic.
- **`artifact`** identifies a published output by `package`, `target`,
  `profile`, `artifact_kind`, `path` and `state` (`rebuilt` or `fresh`;
  scaffolding uses `created` or `skipped`).
  Source builds have null package and profile. Kinds include `executable`,
  `static-library`, `assembly`, `object`, `runtime-inputs`, `tli`, `tlci` and
  `debug-symbols` where produced. Static libraries also report `archive_route`,
  the versioned `archive_profile`, `archive_digest` from the sidecar's
  `runtime-output` field, and `archive_members` in archive order. Member names
  include the placeholder for a library with no emitted modules. The digest
  covers the complete archive, including
  member names, object bytes, and the export index. Private staging files are
  excluded. A rolled-back archive publication emits no artifact records.
  A foreground build terminated by a signal can end before `command-status`.
  A live dependency scheduler reports a terminated worker's status.
  Earlier successful jobs can publish artifacts before a later job fails. Compile
  publishes `assembly`, `ir`, `pic-fixups` and `tli`. Windows COFF batch compile
  publishes each selected `object` or `assembly` as it is written and the
  `result-plan` after all entries succeed.
  Scaffolding reports `package-source`, `scaffold-ignore`, optional
  `scaffold-readme`, `scaffold-license` and `scaffold-ci` files, then
  `package-manifest`. These records have null target and profile, a `path`
  relative to the package root with `/` separators, and a `state` of
  `created`, or `skipped` for an existing file that init preserves.
- **`scaffold-plan`** carries `package`, `artifact_kind` and `path` for
  each file a successful `new --dry-run` or `init --dry-run` would create,
  in publication order. Paths are relative to the package root, as in
  scaffold artifacts. Existing files preserved by init are omitted.
- **`artifact-removed`** carries the removed file or directory's `path`.
  Experiment cleanup reports successful removals in lexical traversal order,
  with each directory following its contents. In a dry run, the removal list
  is human progress on stderr.
- **`cache-location`** gives the effective `root`, selected `manifest_path`,
  and its `origin` (`default` or `configured`).
- **`cache-inventory`** and **`cache-lock`** carry an observed `state`. The
  latter also carries the lockfile `path`. An invalid lock yields an inventory
  error and leaves the orphan set unknown.
- **`cache-reference`** and **`cache-orphan`** carry the cache-relative
  `path`, `slot_id` (the v2 slot name, SHA-256 of the URL and `#`-separated
  commit), `commit`, observed `state`, nullable `detail`, and nullable
  `size_bytes`. An orphan's `commit` is empty when its metadata cannot identify
  the slot.
  `cache verify` sets both `state` and `integrity` to `verified` for a
  reference whose locked source inventory passed verification. Other records
  carry `unverified` integrity. A reference also carries the
  `dependency` alias, `remote`, `remote_id` (SHA-256 of the declared URL),
  `pin_kind` and `pin_value`. Credential-bearing remote names and pin values
  are redacted. The slot ID identifies the physical slot.
- **`cache-prune`** carries an `action` (`candidate`, `pruned`, `skipped`,
  `restored`, `purged` or `error`), the v2 `slot` name (`-` when an error has
  no slot), and a `detail`: the reason, or the token of a pruned, restored or
  purged entry.
- **`cache-inventory-error`** carries `scope` and a stable `message`
  describing a lock read or cache traversal failure.
- **`git-invocation`** carries `operation`, a null `dependency`, and
  `exit_code` (null for a process error) of a compiler identity lookup. The
  record excludes arguments, environment and child output.
- **`git-fetch`** carries the package `dependency` alias and the `outcome` of
  its native fetch (`fetched`, `resolved` for a ref listing alone, or
  `failed`). The record excludes the remote and server output.
- **`git-cache`** carries the `dependency` alias, the `cache` layout
  (`legacy` or `versioned`), and the `outcome` (`hit`, `miss`, `corrupt`,
  `published`, or `reused`). A fetch can report a miss or corrupt entry and
  subsequently publish a checkout or reuse one published by another process.
- **`package-lock`** carries the lockfile `path` and `outcome` (`replayed`,
  `unchanged`, `reused`, `published`, or `failed`). The `dependency` alias is
  present on replay and null for lockfile-wide outcomes. A transaction error
  can follow publication if releasing the lock fails.
- **`link-plan`** carries `target` and the ordered native declaration
  `inputs` with `kind`, `value` and `declared_by`. Repeated declarations are
  preserved. For source builds and runs, entries from `extern` metadata name
  the external symbol and its declaring source path. They precede command-line
  entries, whose `declared_by` is the option spelling. When a Windows link selects an external linker, `external_reason`
  identifies the requested debug or native feature, or the unresolved symbol.
  `native-tool` carries `role`, `tool`, `target` and `exit_code`.
  The current roles are `linker` and `archiver`. An exit code of null means
  the tool failed to start or report a status.
- **`package-result`** carries the completed job's `package`, `manifest_path`,
  `target`, `profile`, and `exit_code`.
- **`check-result`** carries the batch entry's zero-based `index`, `path`
  and `exit_code` after that entry's diagnostics. A batch that processes
  its complete list retains its normal exit code of zero. Use the individual
  results to detect failed entries.
- **`compiler-phase`** carries `phase`, the source `path`, and `duration_ms`
  measured by the host's monotonic clock. The duration can be zero for a short
  operation or null if the clock was unavailable. A record marks the return
  from the measured operation, including a returned error. Read diagnostics
  and result records for the outcome.
- **`compiler-cache`** carries `cache` and `path`. `package-library` reports a
  `result` of `hit` or `miss` for the archive freshness decision when it is
  evaluated. `package-runtime-assembly` reports the freshness decision for
  assembly and runtime artifacts after assembly emission. For these two caches,
  `path` is the runtime artifact path. `prebuilt-stdlib` reports `hit` when
  the build hydrated prebuilt stdlib and `miss` when it used source stdlib.
  Its `path` is the build entry source. `typecheck-prefix` reports `hits`,
  `misses`, and `stores` from the prefix snapshot cache at the end of a compile
  batch, including a batch that stopped at a failed entry. Its `path` is the
  batch list. The counters have the same scope as `--prefix-cache-stats`.
  A compile route that bypasses the prefix snapshot cache can report zero
  for all three counters.
- **`doc-output`** carries `artifact_kind`, nullable `package`, and rendered
  `text` when the document is directed to stdout (for example, via
  `/dev/stdout` on Linux). Other documentation outputs emit an `artifact`
  after each successful write. Documentation artifacts use `target: "any"`
  and a null `profile`. The kinds are `markdown`, `html`, `css`,
  `javascript`, and `search-index`.
- **`doc-open`** reports an `--open` request after the site files are written.
  It carries the index `path`, `state` (`opened`, `skipped` or `failed`),
  nullable `exit_code`, and nullable `message`. The command's status
  reflects site generation. A skipped or failed open leaves a successful
  generation at exit code zero.
- **`doctest-source`** carries the original `path`, one-based fence
  `source_line`, one-based example `index`, `virtual_path`, and extracted
  TypeLisp `text`. Each example's typed diagnostics follow the source record
  when available. Their spans can name the virtual source or imported files.
- **`doctest-result`** carries the same location fields and the
  `expectation` (`check`, `error`, or `run`), whether it was met (`passed`),
  and a nullable failure `message`. An expected type error emits its typed
  diagnostic and a passing result. An extraction error uses `expectation:
  "extract"`, `index: -1` and omits `virtual_path`.
- **`doctest-output`** precedes the result of an executed example. It carries
  the same location fields, the process `exit_code`, `stdout` and `stderr`,
  and the `expected_exit_code`, `expected_stdout` and `expected_stderr`.
  The streams use the doctest comparison's newline normalization. Build and
  check preflights typecheck runnable examples. Use `doc --test` to execute
  those examples and compare their output.
- **`test-discovery`** precedes every other test record, once per discovered
  case in selection order. It carries the case `ordinal` (0-based, shared by
  the case's other records), `suite` (the source), `name`, `path`, one-based
  `line` (null for an integration program), `test_kind` (`inline` or
  `integration`), `selection` (`run`, `ignored` or `slow-skipped`), nullable
  `skip_reason` and `should_fail` rationales, and nullable `timeout_ms`.
- **`test-start`** marks the position of a case that was scheduled to run.
  It carries the identity fields of `test-discovery`. Records follow
  selection order rather than launch time, so `--jobs` and child completion
  order do not change the stream.
- **`test-result`** follows each case's start, or stands alone for a case that
  never started. It carries the identity fields, `status` (`pass`, `fail`,
  `should-fail`, `ignored`, `slow-skipped`, `crash`, `timeout`, `spawn-error`
  or `not-run`), nullable `duration_ms`, nullable `message` (the failure,
  skip or not-run reason), nullable `details` (assertion diagnostics),
  nullable `exit_code`, and the captured `stdout` and `stderr`. Valid UTF-8
  output is a JSON string with `stdout_encoding` or `stderr_encoding` set to
  `utf-8`. Any other byte sequence is RFC 4648 base64 with encoding `base64`.
  With `--isolation in-process` the source shares one child, so per-case
  streams are empty and the source's output follows `--show-output`.
- **`test-summary`** closes each source with its `suite` and per-status
  counts (`pass`, `fail`, `should_fail`, `ignored`, `slow_skipped`, `crash`,
  `timeout`, `spawn_error`, `not_run`), `total`, summed `duration_ms`, and the
  nullable `--shuffle` replay `seed` as a decimal string. A final summary
  with a null `suite` covers the whole command.
- **`macro-expansion`** is the answer of `expand --at`. It carries
  `position_encoding`, the `query` (`path`, `line`, `column`), the selected
  invocation's `macro`, nullable `defined_in` (the path of the defining
  source) and `call_site` span, and `frames` from the outermost enclosing
  invocation to the selected one, each with a one-based `depth`, `macro`,
  `defined_in` and `call_site`. `expansion` is the checked expansion rendered
  as source text. `segments` cut that text into consecutive byte ranges
  (`start`, exclusive `end`, as UTF-8 byte offsets into `expansion`), each
  with `origin` `call-site` (argument syntax, with its `source` span in the
  inspected file) or `generated` (macro output, `source` null).
  `generated_names` lists the names in the rendered text that the macro
  introduced, each with a `kind`: `template`, `hygienic-local` or
  `macro-module-global`. `truncated` is true when the rendering stopped at
  `max_bytes`; `depth_truncated` is true when forms nested deeper than
  `max_depth` are shown as `...`. Diagnostics of a source that does not
  fully check follow the record, and the command then exits nonzero. A
  position without an invocation reports a `command-error`. Paths in this
  record are `/`-separated and relative to the invocation directory, or else
  to the import root that holds them, or else to the invocation directory
  through `..` steps, so the record is the same for any checkout location
  and host. Only a path on another drive keeps its spelling.
- **`macro-invocations`** is the answer of `expand` without `--at`: the same
  `query` with null `line` and `column`, and `invocations`, every invocation
  of the file outer before inner, each with `depth`, `macro`, `defined_in` and
  `call_site`. `truncated` is true when invocations nested deeper than
  `max_depth` or beyond `limit` entries were left out.
- **`macro-declarations`** is the answer of `expand --generated-declarations`:
  `declarations`, each with its `kind` (`define`, `function`, `macro`, `test`,
  `struct`, `enum` or `declarations` for a declaration-generating import), nullable `name`,
  and the generating invocation's `macro`, `defined_in` and `call_site`. With
  `--at`, only the declarations of invocations covering the position are
  listed.
- **`tlci-image`** is the answer of `inspect` for a comptime image. It carries
  the image `path` (relative as for `macro-expansion`, or
  `embedded:stdlib.tlci`), `format_version`, `host_platform` and
  `host_platform_id`, `image_classification`, `callback_abi_version`,
  `producer_compiler_identity`, `source_set_binding` (`state`,
  nullable `schema_version`, nullable `digest`, and `error` when malformed),
  `surface_sections` (`name`, `state`, and `schema_version` and `bytes` when
  present or `error` when malformed), `surface_trust_policy`, `content_hash`,
  `file_size`, `metadata_version`, `package_name`, `package_version`,
  `spmd_callables` (null before metadata v2), `sections` in file order
  (`name`, `offset`, `bytes`, and `records` for a table), and the nullable
  `embedded_loader_macro_count`. Hashes and digests are decimal strings.
  `.tli` interfaces and `inspect sysroot` have a readable report only and
  refuse JSON mode with a `command-error`.
- **`diagnostic-explanation`** is the answer of `explain <code>`. It carries
  the canonical `code`, `category`, `summary`, `description`, nullable shell
  `setup`, `examples` (each with `kind` `failing` or `corrected` and its
  `source`), `fix`, and `links`, the references as strings.
- **`diagnostic-code`** is one registry row of `explain --list` or
  `explain --search`, in registry order. It carries `code`, `category` and
  `summary`.
- **`command-status`** carries `command` and the exit code. It occurs exactly
  once, as the last record of a completed stream. Worker subprocesses
  contribute records in scheduler order and have no command-level status
  record of their own.

The ordinary source-to-assembly route reports `load`, `lower` (including
expansion and checking), `optimize`, and `backend` as each operation runs.
Textual IR and direct COFF batch output report the loading and lowering phases.
Interface-only `compile --emit-tli` reports loading and typechecking.
Source checking reports `read`, `parse`, `load` for import resolution, and
`typecheck`. Package checks report entry loading and typechecking. Package
library builds report `load`, `typecheck`, `lower`, and `emit-modules` when
they reach those operations. A fresh library can return after loading and the
cache lookup. Timings exclude artifact publication and external tools.
Package workers replay telemetry with their other records in scheduler order.
For comparisons between otherwise identical invocations, normalize
`duration_ms`.

A span has a path and start and end positions. The compiler uses one-based
lines and byte columns with `position_encoding: "utf-8"`. The end is exclusive.
Zero denotes an unlocated position. `byte_offset` is zero-based from the
start of the file and is null when the position or its source bytes are
unavailable. Paths use the compiler's original source spelling, including
synthetic sources where applicable. Resolve relative filesystem paths from
the invocation directory. JSON escaping preserves quotes, control characters
and valid UTF-8. Every byte that is outside a valid UTF-8 sequence becomes
U+FFFD in JSON strings, including paths and messages. Paths containing such
bytes cannot be reconstructed from the event stream.
Credential-bearing URLs and versioned Git cache path components that can
contain credentials are masked with `<redacted-remote>`.

[The reference consumer](../examples/cli_events.tl) reads one record at a
time, prints artifact paths and returns the reported command status. It
rejects invalid or incomplete streams and skips event kinds it does not use.

```sh
typelisp build examples/cli_events.tl -o target/cli-events
typelisp build --message-format json --manifest-path typelisp.pkg | target/cli-events
```
