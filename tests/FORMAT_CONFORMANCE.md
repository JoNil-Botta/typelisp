# Format conformance

This is the initial checked slice of [#6651](https://github.com/JoNil-Botta/typelisp/issues/6651).
It covers representative literal grammar, argument selection and evaluation,
shared options, and retained Arguments replay. Production code for these
rows lives in [stdlib.format](../stdlib/format.tl), with stdout and stderr
entry points in [stdlib.io](../stdlib/io.tl).

The open tracker owns full grammar and example coverage, additional selectors
and type categories, package and bootstrap coverage, seeded properties,
allocation measurements and the optional Rust reference generator. Owner
Debug, structural Debug and collection integrations follow #6748, #6749,
#6833 and #6897–#6899. Each allocation class below describes the tested
destination and path. The gate compares output and diagnostics.

Run `TYPELISP_BIN=/path/to/produced/typelisp scripts/verify-format-conformance.sh`
with a locally built compiler that embeds the current stdlib. Each portable
row runs on the current host in isolated directories with prebuilt stdlib
disabled. The source route provides the checked-in stdlib root. The embedded
route supplies no disk stdlib root. Both compare to the same oracle.
Runtime goldens are raw bytes, including high bytes and newline.
Compile failures compare one semantic check diagnostic, preserving the
primary location and source-local expansion spans.

A retained named operand using a call or cast expression directly reproduces
E0205 (reference value would escape lexical scope) on both routes. For example,
`(format.args "{name}" (format.named name (cast 3 : i64)))` fails when the
result is bound and replayed. Binding the value first passes, as does the same
call in a positional slot. The matrix covers those working forms.

The pinned Rust syntax documentation describes a `usize` bound for decimal
integers. The checked-in TypeLisp overflow cases target the signed `i64`
boundary. A local Rust 1.98.0 probe reported a `u16` bound for inline argument
indices, widths and precisions. Rust dynamic counts use `usize` values.

Use `--inventory-only` to check the inventory without running the corpus
and `--self-test` for fail-closed manifest, matrix, CLI registration, fixture
and oracle mutations in a temporary copy.

Add rows in feature ID order to this table and
[`manifest.tsv`](format_conformance/manifest.tsv). Update the manifest count,
the registered [CLI cases](cli/format-conformance.cases) and the two
canonical fixture files named for the feature ID. The initial schema
supports paired source/embedded runtime-success and compile-fail cases.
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
| argument-raw-name | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#syntax) | Raw identifier syntax is rejected inside a placeholder | #6644 | format-conformance-argument-raw-name | none | source+embedded | portable | none | approved-difference | TypeLisp contextual names need no raw-identifier spelling at the binding site. |
| argument-unknown-capture | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#named-parameters) | A name with no explicit operand or lexical binding is diagnosed | #6644 | format-conformance-argument-unknown-capture | none | source+embedded | portable | none | green | - |
| argument-unused-named | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#named-parameters) | Every explicit named operand must be used | #6644 | format-conformance-argument-unused-named | none | source+embedded | portable | none | green | - |
| argument-unused-positional | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#positional-parameters) | Every explicit positional operand must be used | #6644 | format-conformance-argument-unused-positional | none | source+embedded | portable | none | green | - |
| escape-close | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#escaping) | Doubled closing brace emits one brace | #6643 | format-conformance-escape-close | String | source+embedded | portable | string-materialization | green | - |
| escape-open | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#escaping) | Doubled opening brace emits one brace | #6643 | format-conformance-escape-open | String | source+embedded | portable | string-materialization | green | - |
| option-duplicated | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#syntax) | A repeated alternate marker is rejected | #6646 | format-conformance-option-duplicated | none | source+embedded | portable | none | green | - |
| option-order | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#syntax) | A sign after width is rejected | #6646 | format-conformance-option-order | none | source+embedded | portable | none | green | - |
| precision-bytes | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Text precision can split a multibyte UTF-8 sequence | #6797 | format-conformance-precision-bytes | String | source+embedded | portable | string-materialization | approved-difference | TypeLisp counts bytes. Rust counts Unicode scalar values. |
| precision-duplicate-dollar | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | A repeated precision count reference is rejected | #6647 | format-conformance-precision-duplicate-dollar | none | source+embedded | portable | none | green | - |
| precision-duplicate-star | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | A repeated star is rejected | #6647 | format-conformance-precision-duplicate-star | none | source+embedded | portable | none | green | - |
| precision-half-even | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Fixed float precision uses ties-to-even for exact dyadic halves | #6798 | format-conformance-precision-half-even | String | source+embedded | portable | string-materialization | green | - |
| precision-indexed | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Indexed precision does not advance the implicit cursor | #6647 | format-conformance-precision-indexed | String | source+embedded | portable | string-materialization | green | - |
| precision-literal | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | Literal text precision truncates before padding | #6797 | format-conformance-precision-literal | String | source+embedded | portable | string-materialization | green | - |
| precision-missing | [Rust](https://doc.rust-lang.org/1.98.0/std/fmt/#precision) | A precision dot requires a count | #6647 | format-conformance-precision-missing | none | source+embedded | portable | none | green | - |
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
