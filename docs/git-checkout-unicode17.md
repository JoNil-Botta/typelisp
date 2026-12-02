# Git checkout Unicode 17 scalar data

`stdlib.git_checkout_unicode17` provides the scalar tables for the portable
filename collision key tracked in [#7107](https://github.com/JoNil-Botta/typelisp/issues/7107).
It accepts scalar integers. The caller validates UTF-8, applies the filename
policy, concatenates per-scalar `NFKC_CF` mappings, and applies NFC to the
concatenation. The companion data module identifies its schema as
`typelisp-git-checkout-unicode17-v1` and its UCD version as `17.0.0`.

## Inputs

The [vendored UCD files](../tests/fixtures/git-checkout-unicode17/inputs) retain
the exact upstream bytes and notices. Git preserves those bytes on both hosts.
The [Unicode Data Files and Software License](../tests/fixtures/git-checkout-unicode17/UNICODE-LICENSE.txt)
covers the inputs and derived tables.

| Source | Bytes | SHA-256 |
| --- | ---: | --- |
| [DerivedAge.txt](https://www.unicode.org/Public/17.0.0/ucd/DerivedAge.txt) | 138286 | `f8ecdf768bdc210f201abd271d9bc587825618a86a7046a8146cc816393f1998` |
| [DerivedNormalizationProps.txt](https://www.unicode.org/Public/17.0.0/ucd/DerivedNormalizationProps.txt) | 1377582 | `71fd6a206a2c0cdd41feb6b7f656aa31091db45e9cedc926985d718397f9e488` |
| [NormalizationTest.txt](https://www.unicode.org/Public/17.0.0/ucd/NormalizationTest.txt) | 2827429 | `5019ffd530751a741900c849c0e010332f142a3612234639bd200b82138a87db` |
| [PropList.txt](https://www.unicode.org/Public/17.0.0/ucd/PropList.txt) | 145465 | `130dcddcaadaf071008bdfce1e7743e04fdfbc910886f017d9f9ac931d8c64dd` |
| [UnicodeData.txt](https://www.unicode.org/Public/17.0.0/ucd/UnicodeData.txt) | 2198209 | `2e1efc1dcb59c575eedf5ccae60f95229f706ee6d031835247d843c11d96470c` |

These hashes pin 6,686,971 bytes. The Age input assigns 299,448 code points
including 2,048 surrogate code points. The emitted Age ranges cover 297,400
scalar values, including the 66 noncharacters. `status` gives noncharacters
their own result before consulting Age, and private-use scalars are assigned.
The exact normalization corpus retains its physical line numbers and contains
20,040 noncomment records: 20,034 five-column vectors and six `@Part` headers.
The verifier checks its byte pin and parses all five columns. The normalization
implementation in #7107 can use these original lines for conformance reporting.

## Lookup schema

The generated file stores unsigned fixed-width integers as uppercase ASCII
hexadecimal in immutable string literals. Table rows are sorted by lookup key,
and each scalar field uses six digits. Range tables store inclusive endpoints.
The Age and noncharacter rows contain just the endpoints. CCC adds a two-digit
value, and an absent row means CCC zero. Fold ranges add a five-digit span
word, and an absent row means identity. Canonical decomposition rows use one
scalar key and a span word. Composition rows hold the starter, combining
scalar and composite in that order. Full composition exclusions are applied
before emission. Hangul uses the constants in the lookup module and the
algorithm from [Unicode 17 section 3.12](https://www.unicode.org/versions/Unicode17.0.0/core-spec/chapter-3/#G24646).

The high 15 bits of a span word are the offset in the scalar pool. The low five
bits encode the length plus one. The word one represents an explicit empty
fold. The API returns `Identity`, `Empty` or `Mapped` with borrowed coordinates.
`span-at` checks the pool and span bounds. Invalid inputs return the explicit
invalid enum case or `-1` for integer-valued lookup APIs. A valid composition
miss returns zero. Lookup uses binary search and direct indexing without
allocation or startup construction. Only consumers of the checkout data need
its literals.

## Regeneration and verification

Run these commands from the repository root with the published TypeLisp seed or
the current bootstrapped compiler. Paths and file data are passed to TypeLisp
directly. The tools use local bytes and the repository's SHA-256 implementation.

```sh
typelisp run tests/integration/git_checkout_unicode17/generate.tl --stdlib-root stdlib -- tests/fixtures/git-checkout-unicode17/inputs stdlib/git_checkout_unicode17_data.tl
typelisp fmt --check stdlib/git_checkout_unicode17_data.tl
typelisp check stdlib/git_checkout_unicode17.tl --stdlib-root stdlib
typelisp run tests/integration/git_checkout_unicode17/verify.tl --stdlib-root stdlib
```

Successful verification exits with status 42. The native integration manifest
runs the same replay and lookup tests on Linux and Windows. Verification writes
two candidates in a unique directory under `target/exp`, with the second
generation reading a copy of the inputs via an alternate path spelling. It
compares both candidates with the checked-in output, then removes the temporary
files. File-level verification failures use line 0. Structural parsing uses
the original physical line number.

An update requires explicit Unicode-version review. Review the
[normalization rules](https://www.unicode.org/reports/tr15/tr15-57.html) and
[UCD formats](https://www.unicode.org/reports/tr44/tr44-36.html), then pin the
new release URLs, byte sizes, digests, license, parser expectations, counts and
boundary vectors together. Regenerate and verify on both native hosts before
changing the profile. A moving `latest` URL cannot define the checkout key.
