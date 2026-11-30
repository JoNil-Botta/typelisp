# Machine-readable CLI events

Use `typelisp build --message-format json`, `typelisp check --message-format json`,
`typelisp compile --message-format json`, `typelisp lint --message-format json`,
or `typelisp run --message-format json` with the usual source or package
arguments. Add the option among the command's options. The default format is
`human`, which can also be selected explicitly. Lint's `--format` continues to
select the human renderer.

Use `--message-format json-telemetry` with `build`, `check`, or `compile` to
include compiler timings and cache observations in the same NDJSON stream.

JSON mode reserves stdout for UTF-8 NDJSON. Each line is one JSON object with
`schema_version: 1` and a string `kind`. Stderr can carry human progress or
external tool output. Keep the two descriptors separate. Drain stdout as the
command runs. A stream ending without `command-status` is incomplete. If the
event destination fails, the CLI returns nonzero and reports the write failure
on stderr when possible.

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
- **`command-error`** carries a message for a CLI or tool failure without a
  source diagnostic.
- **`artifact`** identifies a published output by `package`, `target`,
  `profile`, `artifact_kind`, `path` and `state` (`rebuilt` or `fresh`).
  Source builds have null package and profile. Kinds include `executable`,
  `static-library`, `assembly`, `object`, `runtime-inputs`, `tli`, `tlci` and
  `debug-symbols` where produced. Private staging files are excluded. Earlier
  successful jobs can publish artifacts before a later job fails. Compile
  publishes `assembly`, `ir`, `pic-fixups` and `tli`. Windows COFF batch compile
  publishes each selected `object` or `assembly` as it is written and the
  `result-plan` after all entries succeed.
- **`link-plan`** carries `target` and the ordered native declaration
  `inputs` with `kind`, `value` and `declared_by`. Repeated declarations are
  preserved. `native-tool` carries `role`, `tool`, `target` and `exit_code`.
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
  `path` is the runtime artifact path. `typecheck-prefix` reports `hits`,
  `misses`, and `stores` from the prefix snapshot cache at the end of a compile
  batch, including a batch that stopped at a failed entry. Its `path` is the
  batch list. The counters have the same scope as `--prefix-cache-stats`.
  A compile route that bypasses the prefix snapshot cache can report zero
  for all three counters.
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

[The reference consumer](../examples/cli_events.tl) reads one record at a
time, prints artifact paths and returns the reported command status. It
rejects invalid or incomplete streams and skips event kinds it does not use.

```sh
typelisp build examples/cli_events.tl -o target/cli-events
typelisp build --message-format json --manifest-path typelisp.pkg | target/cli-events
```
