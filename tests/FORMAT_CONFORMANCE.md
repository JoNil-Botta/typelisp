# Format conformance

This is the checked parity contract of [#6651](https://github.com/JoNil-Botta/typelisp/issues/6651).
It covers literal grammar, argument selection and evaluation, every option of
the shared format spec, the Display, Debug, radix, exponent and pointer
selectors over the primitive categories, owner hooks, and retained Arguments
replay through every destination. Production code for these rows lives in
[stdlib.format](../stdlib/format.tl), with stdout and stderr entry points in
[stdlib.io](../stdlib/io.tl).

The [terminal coverage map](#terminal-coverage-map) gives every production
a status. The checked table at the end of this file holds the rows the gate
runs. The matrix is terminal and #6651 closed on it: every row is checked by
the corpus, an adaptation backed by existing fixtures, or a gap or divergence
owned by one open issue that flips its row to Checked when it lands. The Debug
rows exercise the owner builders from #6748, byte lists from #6899 and the
canonical Map/Set order from #6833. Each allocation class
describes the tested destination and path. The gate compares output and
diagnostics.

Run `TYPELISP_BIN=/path/to/produced/typelisp scripts/verify-format-conformance.sh`
with a bootstrap compiler and its matching host stdlib sysroot. Each
`source+embedded` row runs on the current host in isolated directories with
prebuilt stdlib disabled. The source route provides the checked-in stdlib root.
The embedded route supplies no disk stdlib root. Both compare to the same oracle.
Runtime goldens are raw bytes, including high bytes and newline.
Compile failures compare one semantic check diagnostic, preserving the
primary location and source-local expansion spans.

The package row stages the existing `format_debug_owner_alpha.tl` and
`format_arguments_owner.tl` integration modules as library dependencies.
The consumer imports their public modules and derives Debug for a wrapper
containing a dependency type. It also derives Debug for a generated Option
whose payload uses the second custom Debug hook. The fixture checks both
`Some(2A)` and `None`. One variant typechecks the package with disk stdlib
sources and prebuilt stdlib disabled. A fresh variant builds and runs the
release package with the installed sysroot. Both host gates compare the release
executable's output to the same Rust golden, including embedded and final LF bytes.

Retained named integer literals, casts, and calls are evaluated once and can
be replayed by value. The integration fixture `tests/integration/format_arguments.tl`
checks evaluation order and repeated replay. The safety fixture
`tests/safety/format_arguments_lifetime_escape_reject.tl` checks E0205 when
a retained borrow would outlive its owner.

The pinned Rust syntax documentation describes a `usize` bound for decimal
integers. The checked-in TypeLisp overflow cases target the signed `i64`
boundary. A local Rust 1.98.0 probe reported a `u16` bound for inline argument
indices, widths and precisions. Rust dynamic counts use `usize` values.

Use `--inventory-only` to check the inventory without running the corpus
and `--self-test` for fail-closed manifest, matrix, CLI registration, fixture
and oracle mutations in a temporary copy.

### Seeded template properties

The offline verifier runs the two checked seeds in
[`seeded-templates.in`](format_conformance/property/seeded-templates.in).
Each seed generates nine valid templates and six malformed templates. The
valid templates include empty and nonempty literals, escaped braces, and six
rotations of Display, Debug, binary, octal, and lower/upper hex through
implicit, indexed, named and captured arguments. The malformed cases exercise
unmatched braces, an unknown selector, option order, missing precision and
interior whitespace. The checked
[`seeded-templates.expected`](format_conformance/property/seeded-templates.expected)
lists the cases required for every seed.

The generator models literal bytes and small integer conversions while
constructing the valid templates. The malformed cases reuse the exact
semantic diagnostics of the matching checked fixtures, including source
spans. The verifier regenerates the corpus in a second directory, compares
the generated files byte for byte, and executes both copies against the
same oracles on the source and embedded routes. It checks the labels in actual
output against the required cases in seed order and verifies that each seed
produces a distinct sequence of positive format literals.

Select just the checked property case with
`scripts/verify-codegen-cases.sh --only format-conformance-seeded-templates tests/cli/format-conformance.cases`.
Use `scripts/verify-format-conformance.sh --property-sweep` for the larger
offline run of 16 seeds (1001–1016), with the same route and replay checks.
Set `TYPELISP_BIN` to the built compiler for either command. The checked case
has a 120-second deadline, and the maintainer sweep has a 360-second deadline.

### Replay against Rust 1.98.0

The normal conformance gate runs offline with the checked fixtures and a
TypeLisp compiler. To reproduce the reference separately, use the installed
Rust 1.98.0 toolchain:

```sh
RUSTUP_TOOLCHAIN=1.98.0 scripts/generate-format-rust-reference.sh
```

The maintainer script checks the full `rustc --version` string. It saves
raw outputs and source SHA-256 values below
`target/exp/format-rust-reference/` and compares them with the checked
artifacts. Pass `--emit` to refresh green runtime goldens and the Rust
reference artifacts. The Rust inputs contain independent formatting
expressions and compile probes. The TypeLisp semantic diagnostics and TypeLisp
goldens for approved differences are maintained separately. The Rust precision
example emits both UTF-8 bytes of `é`, while TypeLisp emits its leading byte.
The other approved runtime adaptations exercise matching bytes after using
Rust's count types, pointer safety rules or Arguments borrowing rules.

The documented example that returns a formatted String from two parameters
uses an owned String parameter in TypeLisp. The direct translation with
a borrowed `str` parameter currently raises E0205 when returning the
formatted String. The package case covers nested structural Debug. Examples that require the
remaining collection integrations or a user-defined Binary selector remain open.

### Terminal coverage map

Every stable Rust 1.98.0 `std::fmt` production, option, selector and macro
role maps to one status. **Checked** names the feature IDs of the checked
table. **Adaptation** cites the decision that states the TypeLisp difference.
**Gap** and **divergence** name their one open owner issue first.
**Outside the runner** names the existing fixtures for behavior that the
runner schema cannot express. The inventory validator rejects any other
status, an unknown feature ID in a Checked list, a gap without an owner, a
missing cited file, and a checked feature that no coverage row names. The
runner accepts only `portable` rows on the source and embedded routes, with no
allocation kind and no bootstrap route. The gate itself runs on the Linux and
Windows CI lanes. The maintainer Rust generator needs a reproduction policy in
`scripts/` for each new approved runtime difference, so the two runtime
adaptations below stay outside the checked table.

| Area | Rust 1.98.0 production | Status | Evidence |
| --- | --- | --- | --- |
| Text | literal and empty templates | Checked | text-literal, text-empty, rust-doc-raw-text |
| Text | `{{` and `}}` escapes | Checked | escape-open, escape-close, rust-doc-escaping |
| Text | unmatched braces | Checked | unmatched-open, unmatched-close |
| Text | whitespace inside placeholders | Checked, adaptation | whitespace-trailing, whitespace-interior; whitespace-unicode is an approved difference |
| Text | literal template requirement | Checked | template-nonliteral |
| Text | seeded valid and malformed templates: parser termination, repeatable diagnostics and source/embedded byte identity | Checked | seeded-templates |
| Arguments | implicit, indexed (including leading zeroes), named and captured | Checked | argument-implicit, argument-indexed, argument-named, argument-capture |
| Arguments | independent implicit iterator and use accounting | Checked | argument-cursor, argument-missing-implicit, argument-unused-positional, argument-unused-named |
| Arguments | index range and overflow | Checked, adaptation | argument-index-range, argument-index-overflow |
| Arguments | identifier mapping and ordering | Checked | argument-raw-name, argument-bare-underscore, argument-duplicate-name, argument-positional-after-named, argument-unknown-capture |
| Arguments | exactly-once evaluation | Checked | argument-evaluation, replay-evaluation |
| Spec | fill and alignment | Checked, adaptation | align-default, align-left, align-center, align-right, align-fill, rust-doc-fill-alignment; align-fill-multibyte is one byte (SPEC 6.1) |
| Spec | sign `+` and no-op `-` | Checked, adaptation | sign-plus, sign-minus, sign-zero-float, float-special; sign-plus-nonnumeric (SPEC 6.1) |
| Spec | alternate `#` | Checked | alternate, zero-padding-prefix, display-bool-char, debug-pretty-primitive |
| Spec | sign-aware zero padding | Checked | zero-padding, zero-padding-overrides-align, zero-padding-prefix, rust-doc-sign-zero |
| Spec | width: literal, `N$` and `name$` | Checked, adaptation | width-literal, width-indexed, width-named, rust-doc-width, width-count-type, width-overflow |
| Spec | width counts bytes, not Unicode scalars | Adaptation, outside the runner | SPEC 6.1 ("Width counts bytes"); tests/integration/format_width_bytes.tl: `{:>5}` pads `é` with three spaces where Rust pads with four |
| Spec | precision: literal, `N$`, `name$` and `*` | Checked, adaptation | precision-literal, precision-indexed, precision-named, precision-star-implicit, precision-star-indexed, precision-star-named, rust-doc-precision |
| Spec | precision per category | Checked, adaptation | precision-integer-ignored, precision-half-even, precision-debug-float; precision-bytes truncates bytes |
| Spec | malformed, duplicate and out-of-order options | Checked, adaptation | option-order, option-duplicated, precision-missing, precision-duplicate-dollar, precision-duplicate-star, precision-overflow, precision-negative-literal, precision-star-too-few |
| Selectors | Display for every primitive category | Checked | display-integer-extremes, display-float, display-bool-char, float-special, rust-doc-primitive-traits |
| Selectors | Debug `?` | Checked | debug-primitive, debug-float, debug-str-escapes, debug-options |
| Selectors | str and char Debug above ASCII | Adaptation, outside the runner | SPEC 6.1 names the byte-oriented `\xNN` rule an approved difference from Rust's Unicode Debug; stdlib/tests/format_debug_bytes.tl |
| Selectors | pretty Debug `#?` | Checked | debug-pretty-primitive, debug-owner-builders, replay-pretty |
| Selectors | hex Debug `x?` and `X?` | Checked | debug-lower-hex, debug-upper-hex, debug-bytes |
| Selectors | `b`, `o`, `x` and `X` | Checked | selector-binary, selector-octal, selector-lower-hex, selector-upper-hex, selector-radix-widths, selector-radix-type |
| Selectors | `e` and `E` | Checked | selector-lower-exp, selector-upper-exp, selector-exp-values, selector-exp-type, rust-doc-exponent |
| Selectors | `p` | Checked, adaptation | selector-pointer |
| Selectors | `p` and raw-pointer Debug need an unsafe call site | Adaptation, outside the runner | SPEC 6.1; stdlib/tests/format_debug_pointer_safe_reject.tl (the primary span is inside stdlib/format.tl) |
| Selectors | unknown selector | Checked | selector-unknown |
| Types | owner Display through `to-string` and `format-write` | Checked, adaptation | rust-doc-owner-display, package-owner, owner-hook-missing; owner-hook-wrong-signature, owner-hook-ambiguous, owner-hook-direct-ambiguous (SPEC 6.1) |
| Types | custom Debug hooks and builders | Checked | debug-owner-builders, package-owner |
| Types | ByteBuf and borrowed bytes Debug | Checked | debug-bytes |
| Types | derived compact and pretty Debug for language aggregates | Gap | #6749; package-owner covers a derived struct and generated Option |
| Types | generated vector Debug, including consumed cleanup slots | Gap | #6897 |
| Types | generated deque Debug | Gap, adaptation | #6898; debug-deque-cleanup-element checks the #6949 rejection |
| Types | HashMap and Set Debug | Checked, adaptation | debug-map, debug-set; Rust leaves HashMap and HashSet order unspecified, TypeLisp orders entries by their rendered bytes in each mode, so `{:?}` of 9 and 10 is `{10, 9}` (stdlib/tests/format_debug_unordered.tl) |
| Macros | `format!` as `format.format` | Checked | rust-doc-format |
| Macros | `format_args!` as `format.args` | Checked, adaptation | rust-doc-format-args, replay-named, replay-nested, replay-lifetime-escape |
| Macros | `write!` and `writeln!` | Checked | rust-doc-writer, rust-doc-writer-empty, replay-writer, writeln-missing-writer |
| Macros | `print!` and `println!` | Checked | rust-doc-stdout, rust-doc-stdout-empty, replay-stdout |
| Macros | `eprint!` and `eprintln!` | Checked | rust-doc-stderr, rust-doc-stderr-empty, replay-stderr |
| Arguments value | Display and Debug identity, ignored outer options | Checked | replay-display, replay-debug, replay-lower-hex, replay-upper-hex, replay-pretty, replay-outer-options |
| Sinks | first writer failure stops later writes | Outside the runner | SPEC 6.1; tests/integration/format_debug_failure.tl, tests/integration/format_writer_contracts.tl (a failing writer needs Formatter internals) |
| Sinks | stdout and stderr exit on write failure | Adaptation, outside the runner | SPEC 6.1; tests/integration/io_std_write_fail.tl, tests/integration/manifest.d/io-std-write-fail.manifest: TypeLisp exits 134 where Rust panics, after the exact earlier bytes, for every print macro on a closed stream or a reader-less pipe on Linux and Windows. The Linux pipe case ignores SIGPIPE, because the runtime keeps the inherited SIGPIPE action (#11214) |
| Sinks | raw LF bytes on Linux and Windows | Outside the runner | tests/integration/format_stdio_empty_newline_raw.tl |
| Allocation | String, retained plan, direct sink and fallback paths | Outside the runner | allocation class column; tests/integration/format_writer_sinks.tl |
| Literals | unsuffixed integer literals outside `i32` | Divergence | #11004: format arguments such as `3000000000` wrap instead of being rejected |

### Extend the corpus

Add rows in feature ID order to this table and
[`manifest.tsv`](format_conformance/manifest.tsv). Update the manifest count,
the registered [CLI cases](cli/format-conformance.cases) and the two
canonical fixture files named for the feature ID. The schema supports paired
source/embedded runtime-success, compile-fail and property cases, plus the
source-check/installed-release package case.
A green row has `-` in the last column. An approved-difference row records
the tested TypeLisp adaptation there.

| Feature ID | Rust 1.98.0 | TypeLisp behavior | Owner | Case ID | Destination | Route | Platform | Allocation class | Status | Non-equivalence |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| align-center | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#fillalignment) | Explicit center alignment gives the extra byte to the right | #6646 | format-conformance-align-center | String | source+embedded | portable | string-materialization | green | - |
| align-default | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#fillalignment) | Text aligns left and numeric Display aligns right by default | #6646 | format-conformance-align-default | String | source+embedded | portable | string-materialization | green | - |
| align-fill | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#fillalignment) | A single-byte fill precedes alignment | #6646 | format-conformance-align-fill | String | source+embedded | portable | string-materialization | green | - |
| align-fill-multibyte | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#fillalignment) | Multibyte fill is rejected | #6646 | format-conformance-align-fill-multibyte | none | source+embedded | portable | none | approved-difference | TypeLisp fill is one byte. Rust fill is one Unicode scalar. |
| align-left | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#fillalignment) | Explicit left alignment overrides numeric default | #6646 | format-conformance-align-left | String | source+embedded | portable | string-materialization | green | - |
| align-right | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#fillalignment) | Explicit right alignment overrides text default | #6646 | format-conformance-align-right | String | source+embedded | portable | string-materialization | green | - |
| alternate | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#sign0) | Alternate hexadecimal uses a lowercase base prefix | #6781 | format-conformance-alternate | String | source+embedded | portable | string-materialization | green | - |
| argument-bare-underscore | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#syntax) | Bare underscore is rejected as an argument identifier | #6644 | format-conformance-argument-bare-underscore | none | source+embedded | portable | none | green | - |
| argument-capture | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#named-parameters) | A missing explicit name captures the same spelling in the call-site scope | #6644 | format-conformance-argument-capture | String | source+embedded | portable | string-materialization | green | - |
| argument-cursor | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#positional-parameters) | Explicit index and name selections leave the implicit cursor unchanged | #6644 | format-conformance-argument-cursor | String | source+embedded | portable | string-materialization | green | - |
| argument-duplicate-name | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#named-parameters) | Duplicate explicit names are rejected | #6644 | format-conformance-argument-duplicate-name | none | source+embedded | portable | none | green | - |
| argument-evaluation | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#positional-parameters) | Side effects prove exact-once source-order evaluation when literal holes reorder and reuse operands | #6644 | format-conformance-argument-evaluation | String | source+embedded | portable | string-materialization | green | - |
| argument-implicit | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#positional-parameters) | Implicit slots consume consecutive positional arguments | #6644 | format-conformance-argument-implicit | String | source+embedded | portable | string-materialization | green | - |
| argument-index-overflow | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#positional-parameters) | Decimal index beyond signed i64 is rejected | #6644 | format-conformance-argument-index-overflow | none | source+embedded | portable | none | approved-difference | TypeLisp bounds decimal indices by signed i64. Pinned rustc 1.98.0 limits inline integers to u16. |
| argument-index-range | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#positional-parameters) | Index outside the supplied positional list is rejected | #6644 | format-conformance-argument-index-range | none | source+embedded | portable | none | green | - |
| argument-indexed | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#positional-parameters) | Indexed slots allow leading zeroes, reuse and reordering | #6644 | format-conformance-argument-indexed | String | source+embedded | portable | string-materialization | green | - |
| argument-missing-implicit | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#positional-parameters) | Missing implicit positional operand is rejected | #6644 | format-conformance-argument-missing-implicit | none | source+embedded | portable | none | green | - |
| argument-named | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#named-parameters) | Explicit named operand is spelled with format.named and may be reused | #6644 | format-conformance-argument-named | String | source+embedded | portable | string-materialization | green | - |
| argument-positional-after-named | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#named-parameters) | Positional operands after named operands are rejected | #6644 | format-conformance-argument-positional-after-named | none | source+embedded | portable | none | green | - |
| argument-raw-name | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#syntax) | Raw identifier syntax is rejected inside a placeholder | #6644 | format-conformance-argument-raw-name | none | source+embedded | portable | none | green | - |
| argument-unknown-capture | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#named-parameters) | A name with no explicit operand or lexical binding is diagnosed | #6644 | format-conformance-argument-unknown-capture | none | source+embedded | portable | none | green | - |
| argument-unused-named | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#named-parameters) | Every explicit named operand must be used | #6644 | format-conformance-argument-unused-named | none | source+embedded | portable | none | green | - |
| argument-unused-positional | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#positional-parameters) | Every explicit positional operand must be used | #6644 | format-conformance-argument-unused-positional | none | source+embedded | portable | none | green | - |
| debug-bytes | [Rust](https://doc.rust-lang.org/1.98.0/std/primitive.slice.html#impl-Debug-for-%5BT%5D) | ByteBuf and checked byte ranges match Rust byte lists in compact, pretty and hexadecimal Debug | #6899 | format-conformance-debug-bytes | String | source+embedded | portable | string-materialization | green | - |
| debug-deque-cleanup-element | [Rust](https://doc.rust-lang.org/1.98.0/std/collections/struct.VecDeque.html#examples) | Generated deques reject cleanup-owning elements at the macro boundary with one diagnostic | #6949 | format-conformance-debug-deque-cleanup-element | none | source+embedded | portable | none | approved-difference | Generated deques reject cleanup-owning element types at the macro boundary (#6949). Rust formats a VecDeque of Drop-owning elements. |
| debug-float | [Rust](https://doc.rust-lang.org/1.98.0/std/primitive.f64.html#impl-Debug-for-f64) | Float Debug keeps one fractional digit for integral values and switches to exponent form below 1e-4 and from 1e16 | #6747 | format-conformance-debug-float | String | source+embedded | portable | string-materialization | green | - |
| debug-lower-hex | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | `x?` renders integer leaves in lowercase hex and leaves float and str text unchanged | #6747 | format-conformance-debug-lower-hex | String | source+embedded | portable | string-materialization | green | - |
| debug-map | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/struct.Formatter.html#method.debug_map) | Generated Map Debug renders `{k: v}` in compact, pretty and hexadecimal Debug with derived values nested, ordered by rendered key bytes and independent of insertion and removal history | #6833 | format-conformance-debug-map | String | source+embedded | portable | string-materialization | green | - |
| debug-options | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | Numeric Debug applies width, sign and zero padding while quoted str and char Debug ignore width | #6747 | format-conformance-debug-options | String | source+embedded | portable | string-materialization | green | - |
| debug-owner-builders | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/struct.Formatter.html#method.debug_struct) | User-defined list, tuple, struct, map and set builders compose in compact, nested pretty and hexadecimal Debug, including a singleton tuple map key, escaped strings and signed i8 leaves | #6748 | format-conformance-debug-owner-builders | String | source+embedded | portable | string-materialization | green | - |
| debug-pretty-primitive | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#sign0) | `#?` on primitives matches ordinary Debug | #6747 | format-conformance-debug-pretty-primitive | String | source+embedded | portable | string-materialization | green | - |
| debug-primitive | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | `?` renders integers, bool, unit, char and str | #6747 | format-conformance-debug-primitive | String | source+embedded | portable | string-materialization | green | - |
| debug-set | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/struct.Formatter.html#method.debug_set) | Generated Set Debug renders `{e}` in compact, pretty and hexadecimal Debug, ordered by rendered bytes and independent of insertion and removal history | #6833 | format-conformance-debug-set | String | source+embedded | portable | string-materialization | green | - |
| debug-str-escapes | [Rust](https://doc.rust-lang.org/1.98.0/std/primitive.str.html#impl-Debug-for-str) | Quoted Debug escapes the active delimiter, backslash, tab, LF and CR | #6747 | format-conformance-debug-str-escapes | String | source+embedded | portable | string-materialization | green | - |
| debug-upper-hex | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | `X?` renders integer leaves in uppercase hex and leaves float and char text unchanged | #6747 | format-conformance-debug-upper-hex | String | source+embedded | portable | string-materialization | green | - |
| display-bool-char | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#width) | bool and char Display pad and truncate like text and ignore `#` | #6780 | format-conformance-display-bool-char | String | source+embedded | portable | string-materialization | green | - |
| display-float | [Rust](https://doc.rust-lang.org/1.98.0/std/primitive.f64.html#impl-Display-for-f64) | Float Display prints the shortest round-trip decimal without exponent | #6780 | format-conformance-display-float | String | source+embedded | portable | string-materialization | green | - |
| display-integer-extremes | [Rust](https://doc.rust-lang.org/1.98.0/std/primitive.i64.html#impl-Display-for-i64) | Every fixed-width integer prints its minimum or maximum value | #6780 | format-conformance-display-integer-extremes | String | source+embedded | portable | string-materialization | green | - |
| escape-close | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#escaping) | Doubled closing brace emits one brace | #6643 | format-conformance-escape-close | String | source+embedded | portable | string-materialization | green | - |
| escape-open | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#escaping) | Doubled opening brace emits one brace | #6643 | format-conformance-escape-open | String | source+embedded | portable | string-materialization | green | - |
| float-special | [Rust](https://doc.rust-lang.org/1.98.0/std/primitive.f64.html#associatedconstant.NAN) | Infinities and signless NaN under Display, sign, width, precision, exponent and Debug | #6780 | format-conformance-float-special | String | source+embedded | portable | string-materialization | green | - |
| option-duplicated | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#syntax) | A repeated alternate marker is rejected | #6646 | format-conformance-option-duplicated | none | source+embedded | portable | none | green | - |
| option-order | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#syntax) | A sign after width is rejected | #6646 | format-conformance-option-order | none | source+embedded | portable | none | green | - |
| owner-hook-ambiguous | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/trait.Display.html#examples) | Plain and qualified to-string hooks for one nominal are rejected as ambiguous | #6645 | format-conformance-owner-hook-ambiguous | none | source+embedded | portable | none | approved-difference | A plain and a qualified owner hook are ambiguous at the formatting site (SPEC 6.1). Rust rejects the second Display impl as conflicting. |
| owner-hook-direct-ambiguous | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/trait.Display.html#examples) | Plain and qualified format-write hooks for one nominal are rejected as ambiguous | #11008 | format-conformance-owner-hook-direct-ambiguous | none | source+embedded | portable | none | approved-difference | A plain and a qualified direct Formatter hook are ambiguous at the formatting site (SPEC 6.1). Rust rejects the second Display impl as conflicting. |
| owner-hook-missing | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/trait.Display.html#examples) | A nominal without an owner Display hook is rejected | #6645 | format-conformance-owner-hook-missing | none | source+embedded | portable | none | green | - |
| owner-hook-wrong-signature | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/trait.Display.html#examples) | A to-string hook that takes its value by value is rejected | #6645 | format-conformance-owner-hook-wrong-signature | none | source+embedded | portable | none | approved-difference | Owner hooks need the exact `(& T) -> String` signature and are diagnosed at the formatting site (SPEC 6.1). Rust rejects the impl method. |
| package-owner | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | Owner Display, direct Formatter, custom Debug and pretty derived Debug replay identical bytes across destinations | #6651 | format-conformance-package-owner | String+Arguments+writer+stdout+stderr | source-check+installed-release | portable | plan-and-string-and-writer | green | - |
| precision-bytes | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Text precision can split a multibyte UTF-8 sequence | #6797 | format-conformance-precision-bytes | String | source+embedded | portable | string-materialization | approved-difference | TypeLisp counts bytes. Rust counts Unicode scalar values. |
| precision-debug-float | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Float Debug precision uses half-even fixed form and integer Debug ignores it | #6747 | format-conformance-precision-debug-float | String | source+embedded | portable | string-materialization | green | - |
| precision-duplicate-dollar | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | A repeated precision count reference is rejected | #6647 | format-conformance-precision-duplicate-dollar | none | source+embedded | portable | none | green | - |
| precision-duplicate-star | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | A repeated star is rejected | #6647 | format-conformance-precision-duplicate-star | none | source+embedded | portable | none | green | - |
| precision-half-even | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Fixed float precision uses ties-to-even for exact dyadic halves | #6798 | format-conformance-precision-half-even | String | source+embedded | portable | string-materialization | green | - |
| precision-indexed | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Indexed precision does not advance the implicit cursor | #6647 | format-conformance-precision-indexed | String | source+embedded | portable | string-materialization | green | - |
| precision-integer-ignored | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Integer precision is ignored while bool text is truncated | #6647 | format-conformance-precision-integer-ignored | String | source+embedded | portable | string-materialization | green | - |
| precision-literal | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Literal text precision truncates before padding | #6797 | format-conformance-precision-literal | String | source+embedded | portable | string-materialization | green | - |
| precision-missing | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | TypeLisp rejects an empty precision | #6647 | format-conformance-precision-missing | none | source+embedded | portable | none | approved-difference | Rust 1.98.0 accepts an empty precision after the dot. TypeLisp requires an explicit precision count. |
| precision-named | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Named precision is resolved as a count reference | #6647 | format-conformance-precision-named | String | source+embedded | portable | string-materialization | approved-difference | TypeLisp dynamic counts require i64. Rust requires usize. |
| precision-negative-literal | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#syntax) | A negative literal precision is rejected | #6647 | format-conformance-precision-negative-literal | none | source+embedded | portable | none | green | - |
| precision-overflow | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Precision exceeding signed i64 is rejected | #6647 | format-conformance-precision-overflow | none | source+embedded | portable | none | approved-difference | TypeLisp bounds inline precision by signed i64. Pinned rustc 1.98.0 limits inline integers to u16. |
| precision-star-implicit | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Star consumes the count before the implicit value | #6647 | format-conformance-precision-star-implicit | String | source+embedded | portable | string-materialization | green | - |
| precision-star-indexed | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Star advances the cursor once when the value is explicitly indexed | #6647 | format-conformance-precision-star-indexed | String | source+embedded | portable | string-materialization | green | - |
| precision-star-named | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | A named star value leaves the positional cursor after the count | #6647 | format-conformance-precision-star-named | String | source+embedded | portable | string-materialization | green | - |
| precision-star-too-few | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Star precision without a value argument is rejected | #6647 | format-conformance-precision-star-too-few | none | source+embedded | portable | none | green | - |
| replay-debug | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/struct.Arguments.html#method.fmt) | Ordinary Debug renders the same retained-plan bytes as Display | #6747 | format-conformance-replay-debug | Arguments-replay | source+embedded | portable | plan-and-string | green | - |
| replay-display | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/struct.Arguments.html#method.fmt-1) | Display renders the retained plan as a value | #6650 | format-conformance-replay-display | Arguments-replay | source+embedded | portable | plan-and-string | green | - |
| replay-evaluation | [Rust](https://doc.rust-lang.org/1.98.0/std/macro.format_args.html#examples) | Retained construction evaluates positional calls in source order once, then replays without reevaluation | #6650 | format-conformance-replay-evaluation | stdout | source+embedded | portable | plan-and-direct-sink | green | - |
| replay-lifetime-escape | [Rust](https://doc.rust-lang.org/1.98.0/std/macro.format_args.html#argument-lifetimes) | A retained package cannot escape the scope of the anchored local | #6650 | format-conformance-replay-lifetime-escape | none | source+embedded | portable | none | approved-difference | TypeLisp checks the retained package's structural anchor lifetime. Rust applies its own temporary and borrow rules. |
| replay-lower-hex | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/struct.Arguments.html#method.fmt) | Lower-hex Debug leaves inner uppercase hexadecimal intact | #6747 | format-conformance-replay-lower-hex | Arguments-replay | source+embedded | portable | plan-and-string | green | - |
| replay-named | [Rust](https://doc.rust-lang.org/1.98.0/std/macro.format_args.html#examples) | A bound value supplied by format.named can be selected repeatedly in a retained plan | #6650 | format-conformance-replay-named | Arguments-replay | source+embedded | portable | plan-and-string | green | - |
| replay-nested | [Rust](https://doc.rust-lang.org/1.98.0/std/macro.format_args.html#argument-lifetimes) | A locally borrowed String stays live across nested retained Debug replay | #6650 | format-conformance-replay-nested | Arguments-replay | source+embedded | portable | plan-and-string | approved-difference | TypeLisp retains a structural package with checked lexical anchors. Rust Arguments has its documented temporary lifetime constraints. |
| replay-outer-options | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/struct.Arguments.html#method.fmt) | Outer fill, alignment, sign, alternate, width, precision and Debug mode leave the inner plan unchanged | #6747 | format-conformance-replay-outer-options | Arguments-replay | source+embedded | portable | plan-and-string | green | - |
| replay-pretty | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/struct.Arguments.html#method.fmt) | Pretty Debug preserves the inner plan | #6747 | format-conformance-replay-pretty | Arguments-replay | source+embedded | portable | plan-and-string | green | - |
| replay-stderr | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#eprint) | Direct stderr replay and hexadecimal Debug use the same inner plan | #6650 | format-conformance-replay-stderr | stderr | source+embedded | portable | plan-and-direct-sink | green | - |
| replay-stdout | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#print) | Direct stdout replay and pretty Debug use the same inner plan | #6650 | format-conformance-replay-stdout | stdout | source+embedded | portable | plan-and-direct-sink | green | - |
| replay-upper-hex | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/struct.Arguments.html#method.fmt) | Upper-hex Debug preserves the inner plan | #6747 | format-conformance-replay-upper-hex | Arguments-replay | source+embedded | portable | plan-and-string | green | - |
| replay-writer | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#write) | Retained Arguments and nested outer Debug replay into a caller-owned ByteBuf | #6650 | format-conformance-replay-writer | caller-writer | source+embedded | portable | plan-and-direct-sink | green | - |
| rust-doc-escaping | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#escaping) | Rust documented literal-only brace examples emit doubled braces as individual bytes | #6643 | format-conformance-rust-doc-escaping | String | source+embedded | portable | string-materialization | green | - |
| rust-doc-exponent | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Rust documented exponent precision examples distinguish half-even rounding on both sides of a tie | #6783 | format-conformance-rust-doc-exponent | stdout | source+embedded | portable | direct-sink | green | - |
| rust-doc-fill-alignment | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#fillalignment) | Rust documented left, custom fill, center and right examples retain exact space counts | #6646 | format-conformance-rust-doc-fill-alignment | String | source+embedded | portable | string-materialization | green | - |
| rust-doc-format | [Rust](https://doc.rust-lang.org/1.98.0/std/macro.format.html#examples) | Rust format examples and std::fmt usage examples cover composed literal, positional, named and captured operands | #6644 | format-conformance-rust-doc-format | String | source+embedded | portable | string-materialization | approved-difference | TypeLisp uses an owned String in make-string. Returning the formatted String from a borrowed str parameter raises E0205. |
| rust-doc-format-args | [Rust](https://doc.rust-lang.org/1.98.0/std/macro.format_args.html#examples) | Rust documented Arguments example produces the same inner bytes under Debug and Display and materializes a String | #6650 | format-conformance-rust-doc-format-args | Arguments-replay | source+embedded | portable | plan-and-string | green | - |
| rust-doc-owner-display | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | The documented Vector2D Display example writes through the owner formatter hook | #6650 | format-conformance-rust-doc-owner-display | String | source+embedded | portable | string-materialization | green | - |
| rust-doc-precision | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Rust documented precision examples mix indexed, named and star counts with float and text arguments | #6647 | format-conformance-rust-doc-precision | stdout | source+embedded | portable | direct-sink | green | - |
| rust-doc-primitive-traits | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | Rust documented primitive Display and Debug contrast and locale-independent float Display | #6747 | format-conformance-rust-doc-primitive-traits | String | source+embedded | portable | string-materialization | green | - |
| rust-doc-raw-text | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#usage) | Display output preserves NUL, high UTF-8 bytes, trailing spaces and CRLF | #6643 | format-conformance-rust-doc-raw-text | String | source+embedded | portable | string-materialization | green | - |
| rust-doc-sign-zero | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#sign0) | Rust documented sign and zero-padding examples include negative values and a hexadecimal prefix | #6646 | format-conformance-rust-doc-sign-zero | String | source+embedded | portable | string-materialization | green | - |
| rust-doc-stderr | [Rust](https://doc.rust-lang.org/1.98.0/std/macro.eprintln.html#examples) | Rust documented eprint and eprintln examples preserve a shared stderr stream | #6650 | format-conformance-rust-doc-stderr | stderr | source+embedded | portable | direct-sink | green | - |
| rust-doc-stderr-empty | [Rust](https://doc.rust-lang.org/1.98.0/std/macro.eprintln.html#examples) | The empty eprintln form writes one raw LF byte | #6985 | format-conformance-rust-doc-stderr-empty | stderr | source+embedded | portable | direct-sink | green | - |
| rust-doc-stdout | [Rust](https://doc.rust-lang.org/1.98.0/std/macro.println.html#examples) | Rust documented stdout examples cover literal text, interpolation, lexical capture and retained Arguments | #6650 | format-conformance-rust-doc-stdout | stdout | source+embedded | portable | plan-and-direct-sink | green | - |
| rust-doc-stdout-empty | [Rust](https://doc.rust-lang.org/1.98.0/std/macro.println.html#examples) | The documented empty println form writes one raw LF byte | #6985 | format-conformance-rust-doc-stdout-empty | stdout | source+embedded | portable | direct-sink | green | - |
| rust-doc-width | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#width) | Rust documented width examples include indexing the count before the argument and capturing a named count | #6647 | format-conformance-rust-doc-width | stdout | source+embedded | portable | direct-sink | green | - |
| rust-doc-writer | [Rust](https://doc.rust-lang.org/1.98.0/std/macro.write.html#examples) | Rust documented write and writeln examples cover byte and text sinks, literal and interpolated writes and LF bytes | #6650 | format-conformance-rust-doc-writer | caller-writer | source+embedded | portable | direct-sink | green | - |
| rust-doc-writer-empty | [Rust](https://doc.rust-lang.org/1.98.0/std/macro.writeln.html#examples) | The documented writer-only form writes one raw LF byte | #6985 | format-conformance-rust-doc-writer-empty | caller-writer | source+embedded | portable | direct-sink | green | - |
| seeded-templates | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#syntax) | Seeded small templates exercise literal bytes, brace escapes, argument and selector combinations, and malformed grammar on both stdlib routes. | #6651 | format-conformance-seeded-templates | String | source+embedded | portable | string-materialization | green | - |
| selector-binary | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | Binary selector formats an integer in base two | #6781 | format-conformance-selector-binary | String | source+embedded | portable | string-materialization | green | - |
| selector-exp-type | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/trait.LowerExp.html#implementors) | `e` on a String is rejected | #6783 | format-conformance-selector-exp-type | none | source+embedded | portable | none | green | - |
| selector-exp-values | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/trait.LowerExp.html#examples) | `e` and `E` normalize zero, integers, f32 and explicit precision | #6783 | format-conformance-selector-exp-values | String | source+embedded | portable | string-materialization | green | - |
| selector-lower-exp | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | Lower exponent selector normalizes the significand | #6783 | format-conformance-selector-lower-exp | String | source+embedded | portable | string-materialization | green | - |
| selector-lower-hex | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | Lower hexadecimal preserves the nominal width of negative i8 | #6781 | format-conformance-selector-lower-hex | String | source+embedded | portable | string-materialization | green | - |
| selector-octal | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | Octal selector formats an integer in base eight | #6781 | format-conformance-selector-octal | String | source+embedded | portable | string-materialization | green | - |
| selector-pointer | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/trait.Pointer.html#examples) | Pointer formatting of null has a stable hexadecimal spelling | #6782 | format-conformance-selector-pointer | String | source+embedded | portable | string-materialization | approved-difference | TypeLisp requires an unsafe call site to disclose an address. |
| selector-radix-type | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/trait.UpperHex.html#implementors) | A radix selector on a float is rejected | #6781 | format-conformance-selector-radix-type | none | source+embedded | portable | none | green | - |
| selector-radix-widths | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/trait.LowerHex.html#examples) | Radix selectors render the two's-complement bits of each integer width | #6781 | format-conformance-selector-radix-widths | String | source+embedded | portable | string-materialization | green | - |
| selector-unknown | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | An unrecognized selector is rejected | #6646 | format-conformance-selector-unknown | none | source+embedded | portable | none | green | - |
| selector-upper-exp | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | Upper exponent selector uses the uppercase exponent marker | #6783 | format-conformance-selector-upper-exp | String | source+embedded | portable | string-materialization | green | - |
| selector-upper-hex | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | Upper hexadecimal preserves the nominal width of negative i8 | #6781 | format-conformance-selector-upper-hex | String | source+embedded | portable | string-materialization | green | - |
| sign-minus | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#sign0) | The minus flag leaves positive and negative spellings unchanged | #6646 | format-conformance-sign-minus | String | source+embedded | portable | string-materialization | green | - |
| sign-plus | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#sign0) | The plus flag adds an explicit sign to nonnegative numbers | #6646 | format-conformance-sign-plus | String | source+embedded | portable | string-materialization | green | - |
| sign-plus-nonnumeric | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#sign0) | `+` on a String is rejected | #6646 | format-conformance-sign-plus-nonnumeric | none | source+embedded | portable | none | approved-difference | TypeLisp rejects the `+` sign for nonnumeric values (SPEC 6.1). Rust ignores it for str. |
| sign-zero-float | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#sign0) | Signed zero, NaN, plus and sign-aware zero padding for floats | #6646 | format-conformance-sign-zero-float | String | source+embedded | portable | string-materialization | green | - |
| template-nonliteral | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#usage) | A non-literal template is rejected | #6644 | format-conformance-template-nonliteral | none | source+embedded | portable | none | green | - |
| text-empty | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#usage) | Empty literal renders zero bytes | #6643 | format-conformance-text-empty | String | source+embedded | portable | string-materialization | green | - |
| text-literal | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#usage) | Literal-only template preserves spaces and LF | #6643 | format-conformance-text-literal | String | source+embedded | portable | string-materialization | green | - |
| unmatched-close | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#escaping) | Unmatched closing brace is rejected | #6643 | format-conformance-unmatched-close | none | source+embedded | portable | none | green | - |
| unmatched-open | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#escaping) | Unmatched opening brace is rejected | #6643 | format-conformance-unmatched-open | none | source+embedded | portable | none | green | - |
| whitespace-interior | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#syntax) | Interior whitespace in the argument token is rejected | #6644 | format-conformance-whitespace-interior | none | source+embedded | portable | none | green | - |
| whitespace-trailing | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#syntax) | ASCII space, tab, LF and CR are accepted at the end of a placeholder | #6644 | format-conformance-whitespace-trailing | String | source+embedded | portable | string-materialization | green | - |
| whitespace-unicode | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#syntax) | U+00A0 at the end of a placeholder is rejected | #6644 | format-conformance-whitespace-unicode | none | source+embedded | portable | none | approved-difference | TypeLisp accepts ASCII trailing whitespace. Rust accepts Unicode whitespace. |
| width-count-type | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#width) | Dynamic width rejects exact non-i64 source types | #6647 | format-conformance-width-count-type | none | source+embedded | portable | none | approved-difference | TypeLisp dynamic counts require i64. Rust requires usize. |
| width-indexed | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#width) | Indexed width consumes a use without advancing the independent value cursor | #6647 | format-conformance-width-indexed | String | source+embedded | portable | string-materialization | green | - |
| width-literal | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#width) | Width is a minimum and never truncates a value | #6646 | format-conformance-width-literal | String | source+embedded | portable | string-materialization | green | - |
| width-named | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#width) | Named dynamic width uses an explicit i64 count | #6647 | format-conformance-width-named | String | source+embedded | portable | string-materialization | approved-difference | TypeLisp dynamic counts require i64. Rust requires usize. |
| width-overflow | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#width) | Width exceeding signed i64 is rejected | #6646 | format-conformance-width-overflow | none | source+embedded | portable | none | approved-difference | TypeLisp bounds inline width by signed i64. Pinned rustc 1.98.0 limits inline integers to u16. |
| writeln-missing-writer | [Rust](https://doc.rust-lang.org/1.98.0/std/macro.writeln.html#examples) | `writeln!` without a writer is rejected | #6985 | format-conformance-writeln-missing-writer | none | source+embedded | portable | none | green | - |
| zero-padding | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#sign0) | Zero padding takes precedence over fill and alignment and follows sign and prefix | #6646 | format-conformance-zero-padding | String | source+embedded | portable | string-materialization | green | - |
| zero-padding-overrides-align | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#sign0) | The `0` flag overrides fill and alignment for numbers but not for text | #6646 | format-conformance-zero-padding-overrides-align | String | source+embedded | portable | string-materialization | green | - |
| zero-padding-prefix | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#sign0) | Zero padding goes after the sign and the alternate radix prefix | #6781 | format-conformance-zero-padding-prefix | String | source+embedded | portable | string-materialization | green | - |
