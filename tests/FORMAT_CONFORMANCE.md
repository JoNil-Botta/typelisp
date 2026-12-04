# Format conformance

This is the initial checked slice of [#6651](https://github.com/JoNil-Botta/typelisp/issues/6651).
It covers representative literal grammar, argument selection and evaluation,
shared options, and retained Arguments replay. Production code for these
rows lives in [stdlib.format](../stdlib/format.tl), with stdout and stderr
entry points in [stdlib.io](../stdlib/io.tl).

The open tracker owns remaining grammar and example coverage, additional
selectors and type categories, bootstrap coverage, and allocation measurements.
The Debug rows exercise the owner builders from #6748, byte lists from #6899
and explicit structural derive from #6749. HashMap/Set, vector and deque Debug
remain tracked by #6833, #6897 and #6898. Each allocation class describes the
tested destination and path. The gate compares output and diagnostics.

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
| debug-owner-builders | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/struct.Formatter.html#method.debug_struct) | User-defined list, tuple, struct, map and set builders compose in compact, nested pretty and hexadecimal Debug, including a singleton tuple map key, escaped strings and signed i8 leaves | #6748 | format-conformance-debug-owner-builders | String | source+embedded | portable | string-materialization | green | - |
| escape-close | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#escaping) | Doubled closing brace emits one brace | #6643 | format-conformance-escape-close | String | source+embedded | portable | string-materialization | green | - |
| escape-open | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#escaping) | Doubled opening brace emits one brace | #6643 | format-conformance-escape-open | String | source+embedded | portable | string-materialization | green | - |
| option-duplicated | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#syntax) | A repeated alternate marker is rejected | #6646 | format-conformance-option-duplicated | none | source+embedded | portable | none | green | - |
| option-order | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#syntax) | A sign after width is rejected | #6646 | format-conformance-option-order | none | source+embedded | portable | none | green | - |
| package-owner | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | Owner Display, direct Formatter, custom Debug and pretty derived Debug replay identical bytes across destinations | #6651 | format-conformance-package-owner | String+Arguments+writer+stdout+stderr | source-check+installed-release | portable | plan-and-string-and-writer | green | - |
| precision-bytes | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Text precision can split a multibyte UTF-8 sequence | #6797 | format-conformance-precision-bytes | String | source+embedded | portable | string-materialization | approved-difference | TypeLisp counts bytes. Rust counts Unicode scalar values. |
| precision-duplicate-dollar | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | A repeated precision count reference is rejected | #6647 | format-conformance-precision-duplicate-dollar | none | source+embedded | portable | none | green | - |
| precision-duplicate-star | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | A repeated star is rejected | #6647 | format-conformance-precision-duplicate-star | none | source+embedded | portable | none | green | - |
| precision-half-even | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Fixed float precision uses ties-to-even for exact dyadic halves | #6798 | format-conformance-precision-half-even | String | source+embedded | portable | string-materialization | green | - |
| precision-indexed | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Indexed precision does not advance the implicit cursor | #6647 | format-conformance-precision-indexed | String | source+embedded | portable | string-materialization | green | - |
| precision-literal | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Literal text precision truncates before padding | #6797 | format-conformance-precision-literal | String | source+embedded | portable | string-materialization | green | - |
| precision-missing | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | TypeLisp rejects an empty precision | #6647 | format-conformance-precision-missing | none | source+embedded | portable | none | approved-difference | Rust 1.98.0 accepts an empty precision after the dot. TypeLisp requires an explicit precision count. |
| precision-named | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Named precision is resolved as a count reference | #6647 | format-conformance-precision-named | String | source+embedded | portable | string-materialization | approved-difference | TypeLisp dynamic counts require i64. Rust requires usize. |
| precision-overflow | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Precision exceeding signed i64 is rejected | #6647 | format-conformance-precision-overflow | none | source+embedded | portable | none | approved-difference | TypeLisp bounds inline precision by signed i64. Pinned rustc 1.98.0 limits inline integers to u16. |
| precision-star-implicit | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Star consumes the count before the implicit value | #6647 | format-conformance-precision-star-implicit | String | source+embedded | portable | string-materialization | green | - |
| precision-star-indexed | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Star advances the cursor once when the value is explicitly indexed | #6647 | format-conformance-precision-star-indexed | String | source+embedded | portable | string-materialization | green | - |
| precision-star-named | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | A named star value leaves the positional cursor after the count | #6647 | format-conformance-precision-star-named | String | source+embedded | portable | string-materialization | green | - |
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
| selector-lower-exp | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | Lower exponent selector normalizes the significand | #6783 | format-conformance-selector-lower-exp | String | source+embedded | portable | string-materialization | green | - |
| selector-lower-hex | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | Lower hexadecimal preserves the nominal width of negative i8 | #6781 | format-conformance-selector-lower-hex | String | source+embedded | portable | string-materialization | green | - |
| selector-octal | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | Octal selector formats an integer in base eight | #6781 | format-conformance-selector-octal | String | source+embedded | portable | string-materialization | green | - |
| selector-pointer | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/trait.Pointer.html#examples) | Pointer formatting of null has a stable hexadecimal spelling | #6782 | format-conformance-selector-pointer | String | source+embedded | portable | string-materialization | approved-difference | TypeLisp requires an unsafe call site to disclose an address. |
| selector-unknown | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | An unrecognized selector is rejected | #6646 | format-conformance-selector-unknown | none | source+embedded | portable | none | green | - |
| selector-upper-exp | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | Upper exponent selector uses the uppercase exponent marker | #6783 | format-conformance-selector-upper-exp | String | source+embedded | portable | string-materialization | green | - |
| selector-upper-hex | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#formatting-traits) | Upper hexadecimal preserves the nominal width of negative i8 | #6781 | format-conformance-selector-upper-hex | String | source+embedded | portable | string-materialization | green | - |
| sign-minus | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#sign0) | The minus flag leaves positive and negative spellings unchanged | #6646 | format-conformance-sign-minus | String | source+embedded | portable | string-materialization | green | - |
| sign-plus | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#sign0) | The plus flag adds an explicit sign to nonnegative numbers | #6646 | format-conformance-sign-plus | String | source+embedded | portable | string-materialization | green | - |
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
| zero-padding | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#sign0) | Zero padding takes precedence over fill and alignment and follows sign and prefix | #6646 | format-conformance-zero-padding | String | source+embedded | portable | string-materialization | green | - |
