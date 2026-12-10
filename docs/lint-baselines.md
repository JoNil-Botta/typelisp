# Lint baselines

Generate a baseline from the same package, source set, target, cfgs and lint switches that CI checks. The command still prints each enabled finding.

```sh
typelisp lint --manifest-path typelisp.pkg --generate-baseline lint-debt.jsonl
typelisp lint --manifest-path typelisp.pkg --baseline lint-debt.jsonl --baseline-ratchet stale
```

For individual files, the default root is the current directory and the default package identity is `sources`. Package mode uses the manifest directory and package name. To share an artifact between checkouts, pass the same package identity and select the corresponding local root on each host.

```sh
typelisp lint src/a.tl src/b.tl --baseline-root . --baseline-package my-app --baseline lint-debt.jsonl
```

| Option | Meaning |
| --- | --- |
| `--generate-baseline FILE` | Generate a complete artifact. An existing file must decode as a valid baseline for this package. Publication stages the bytes beside the destination and checks that the original baseline is still current. |
| `--baseline FILE` | Read and validate the baseline, print current diagnostics, then report matches, new findings, stale entries and ambiguous findings. |
| `--baseline-ratchet report\|stale` | In check mode, report stale entries (default) or also fail for them. |
| `--baseline-root DIR` | Remap source paths under this directory to canonical package-relative paths. Each input must appear once under the root. |
| `--baseline-package NAME` | Set the portable artifact identity explicitly. |
| `--baseline-generated PATH` | Mark this checked-in package-relative source as generated. Repeat for more files. |

`--check` keeps its existing all-findings exit behavior. Both `lint` and `config show --lint` reject `--check` when a manifest or CLI flag selects an active baseline. Package lint reads the active project, profile, and target policy. For example, this package generates its baseline in the dev profile and checks it when lint selects the release profile.

```lisp
(package (name "app") (version "1")
  (lint (rule unused-variable deny) (baseline generate "debt.jsonl"))
  (profile release (lint (baseline check "debt.jsonl"))))
```

From any directory in that package, run `typelisp lint` to generate the file and `typelisp lint --release --baseline-ratchet stale` to check it. A manifest path binds to its declaring file. A CLI baseline path binds to the invocation directory. A ratchet-only flag keeps the configured path. Use `typelisp config show --lint --release --baseline-ratchet stale` to inspect both origins. `--baseline-generated` marks explicit artifact-relative source paths after remapping.

## Results and exit status

An allowed finding is outside the baseline set. A warning remains visible and permits success. A new deny fails, a matched deny is grandfathered, and a forbid always fails. A local `lint-allow` directive can suppress a warning or deny. A forbid remains visible and fails even with that directive. Lint considers the selected cfg branches when collecting findings. Activating a branch can introduce new debt. Each old row can account for one current finding. An ambiguous or unbaselineable finding consumes no row and follows new-finding policy. Generation fails if any enabled finding is unbaselineable or forbidden. A failed generation leaves the previous artifact available.

Exit **0** means generation succeeded or the check passed its ratchet. Exit **1** means lint analysis, finding policy or the stale ratchet failed. Exit **2** reports a baseline usage, validation, limit, read or publication failure.

`lint --message-format json` reports manifest errors as diagnostics with source spans and CLI errors as `command-error` records before the final `command-status`. On success, `config show --lint --format json` prints one settings document. Its error output follows the same event format.

Generators stage output in the destination directory. A generator acquires the sibling directory `FILE.lint-baseline.lock`, checks the destination against the bytes read at startup, and renames the staged file while holding the lock. A busy lock or changed destination yields status 2. If the process is killed during publication, confirm that it has exited before removing its leftover lock directory and retrying.

## Format version 1

The artifact is UTF-8 JSON Lines with LF line endings and a final newline. The header has the fields `version` and `package`. Each subsequent object has these fields in order.

| Field | Contents |
| --- | --- |
| `path` | Normalized package-relative source path with slash separators. |
| `owner` | Versioned declaration kind and written name, or a file owner. Semantic findings also qualify the enclosing function. |
| `rule` | Stable lint registry identifier. |
| `kind` | `binding-v1` for a resolved declaration or binding, or `tokens-v1` for a bounded source form. |
| `anchor` | Length-framed identity components. Token anchors carry token kind and exact spelling, skipping comments and whitespace. Binding anchors use the declaration form and lexical context. Member anchors include the owning nominal. Macro argument anchors carry call-site context. |
| `provenance` | `editable-source`, `macro-argument` or `checked-generated`. Synthetic or unreliable semantic origins without exact physical provenance cannot match. |
| `occurrence` | Zero-based ordinal within an identical group. Adding one indistinguishable occurrence produces one new finding. |

Rows sort by the unsigned UTF-8 bytes of path, owner, rule ID, anchor kind, anchor and provenance, followed by numeric occurrence. Coordinates, checker handles, and diagnostic wording can change independently of the artifact. Moving a form within its owner can preserve its key. Renaming its owner changes it. Local binding anchors distinguish the arms of enclosing `if` forms. When several declarations in the same function have the same local anchor, a discarded must-use value from any of them is ambiguous, including when only one declaration has a discarded use.

The decoder requires canonical bytes, known rule IDs, dense ordinals and in-root paths. Duplicate rows, alternate escaping, malformed UTF-8, unknown fields, unsupported versions and mismatched package names are errors. Version 1 limits an artifact to 16 MiB and 65,536 rows. Fields are bounded to 8,192 bytes and a physical anchor to 256 tokens. An oversized source anchor is reported as unbaselineable.

## Repository baseline

The repository lint gate (`scripts/check-tl-lint.sh`) records existing findings of default rules under `scripts/typelisp-source-lint-baseline.d/` (package `typelisp`, root the repository). The rows of each source live in their own shard named after its repository path, `scripts/typelisp-source-lint-baseline.d/<path>.jsonl` (for example `src/main.tl.jsonl`), without the artifact header and in canonical order; a source without debt has no shard. A change to one source's debt touches only that source's shard, so concurrent changes to different sources never edit the same file. The gates assemble a chunk's artifact from its sources' shards (`lint_baseline_select` in `scripts/lib-lint-baseline.sh`) before passing it to `--baseline`. A gate chunk with no baseline rows still fails on every finding as with `--check`. A chunk with rows checks against its own rows and fails on any `new` or `ambiguous-or-unbaselineable` finding, so a new finding in any file fails. Matched rows may only shrink. After fixing debt, regenerate the baseline from the same source set and commit the changed shards:

```sh
TYPELISP_LINT_BASELINE_GENERATE=1 TYPELISP_LINT_WORKERS=2 scripts/check-tl-lint.sh
```

Generation lints each chunk twice, for the host and for the other CI target (Windows on Linux, Linux on Windows), and unions the two artifacts, so a Linux regeneration keeps the debt in Windows `cfg` declarations. It then rewrites the shard directory: rows a source no longer produces on either target are dropped, and a shard left with no rows is deleted. Each host matches its own rows and reports the other host's rows as `stale`; the lint gates fail only on `new` or `ambiguous-or-unbaselineable` findings, so these never fail a gate.

Never regenerate to admit a new finding. Fix it or add a narrow `;; lint-allow: <rule-id>` with a reason instead. `scripts/lint-apply-fixes.sh` applies the machine-applicable fixes from saved `lint --message-format json` output to selected paths.

A source whose typecheck fails is tolerated as with `--check`: its syntax findings are still generated and matched, but its semantic findings (such as `unused-must-use-value`) are absent. Such files are never silent. Each one is listed as a `semantic-skipped <path>` report line (a progress event in JSON mode), and the summary counts them as `semantic-skipped=N`.
