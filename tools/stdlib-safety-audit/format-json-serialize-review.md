# Format, JSON and serialization contracts (#7467)

The [current family audit](format-serialization-audit.md) revisits this inventory on the C155 replay and records the remaining obligations.

The initial review recorded 217 blocked owners and 580 owner/risk pairs. Of these pairs, 36 had both reference fields populated, 118 had only a positive reference, four had only an adversarial reference and 422 had neither. The producer resolved 40 distinct evidence IDs. Each reference identifies a particular observation. Even where both fields resolve, the bounds, lifetime, hook or failure-path obligation can still be open.

The follow-up on `3507800c3` records 222 owners, with five submitted and 217 blocked. It records 592 risk pairs, of which 48 have both witnesses, 120 have a positive witness only, four have an adversarial witness only and 420 have neither. The following review covers the seven owners with new evidence.

On the 144-source base at `0d5322c02`, structural Debug adds three observed macro owners in `format.tl`: `debug-builder-render!`, `debug-registered!` and `debug-registration-call!`. Their coverage is unreviewed. The five submitted Formatter owners retain their checked call closures and evidence across all 32 representative graphs. Structural Debug expansion and registry dispatch still need independent review.

## Typed Formatter state and write wrappers

The five submitted owners operate on typed references and have no unresolved call closure in the checked profiles. The reference rules establish the validity and exclusivity of the borrowed place. Signature elision ties the returned borrow to its sole input lifetime through `tc-elide-output-type`. Assignment applies to the selected place, with type and ownership checks on the replacement. The typed calls in the fixture exercise those guarantees on live storage. [References](../../SPEC.md#310-reference-types-and-borrow-expressions) · [Signature elision](../../SPEC.md#3101-function-signature-lifetime-elision) · [Compiler implementation](../../src/compiler_typecheck_core.tl#L43893) · [Assignment](../../SPEC.md#510-set-place-expr--mutation) · [Fixture](../../tests/integration/format_writer_contracts.tl)

| Owner | Source and preconditions | Fixture assertions |
| --- | --- | --- |
| [`formatter-borrow`](../../stdlib/format.tl#L462) | Returns its live exclusive input directly. Its signature ties the returned reference to the same lifetime. | The update through `selected` is read back as `first-error` from `sink` after the reborrow ends. The second Formatter retains status zero. |
| [`formatter-result`](../../stdlib/format.tl#L471) | Projects one i64 through a live shared reference. It returns `FormatOk` for zero and otherwise copies the exact status into `FormatErr`, whose only payload is an i64. | The initial result still matches `FormatOk` after the source Formatter has changed. A fresh result matches the minimum i64 exactly. |
| [`debug-formatter-ready?`](../../stdlib/format.tl#L2215) | Projects one i64 through a live shared reference and compares it with zero. | The initial status is ready. The same live Formatter with the minimum i64 status is no longer ready. |
| [`debug-note-result!`](../../stdlib/format.tl#L1630) | Pattern matches a typed `FormatResult` and uses an exclusive borrow. The success arm leaves the state intact. The error arm assigns the payload only if the stored status is zero. | Success leaves zero intact, the first error updates the selected Formatter, and the maximum i64 error and a later success leave the first status intact. The second Formatter retains status zero. |
| [`formatter-resume!`](../../stdlib/format.tl#L466) | Stores the typed replacement through the exclusive borrow, then returns its status. The replacement consists of the ordinary function value, context and status. | Replaces the minimum i64 status with zero and then replaces zero with the maximum i64. Checks the returned and stored statuses, both contexts and both installed callbacks. The second Formatter retains its context. |

Both typed writes remain blocked. `formatter-write-raw!` gets the owned input's byte count via a short shared borrow, checks the empty and sticky-status cases, dispatches `formatter.write-raw`, and stores a nonzero result. `formatter-write-string!` delegates directly. The function type rules check the ordinary callback signature and prohibit an unsafe declaration from becoming a plain function value. The i64 context carries no lifetime, ownership or aliasing information. The fixture supplies one ordinary callback, checks call counts for empty, successful and sticky-error writes, and verifies delivery of the context and failing payload by returning the two signed i64 extremes. This supplies resource-state evidence and one ABI witness per wrapper. The call at `format.tl:450:24` remains unresolved, directly for the raw write and transitively for the string write. The typed borrow and this fixture cannot establish caller-specific callback effects, context validity, lifetime or aliasing. [Write wrappers](../../stdlib/format.tl#L442) · [Function types](../../SPEC.md#33-function-types) · [Compiler effect check](../../src/compiler_typecheck_core.tl#L40849)

The address-based write and result helpers still require a live aligned cell and exclusive access where they write. Their raw-pointer projection and callback obligations remain open. The retained-argument renderer, registry allocation and lease protocol, numeric and Debug output bounds, and generated JSON/serializer bodies retain the separate obligations below. The nine existing generated identity pins belong to JSON and serializer declarations. The five newly submitted owners are source declarations.

### Local replay

Set and export `TYPELISP_BIN` to an absolute path to the campaign compiler with its matching sysroot. Run the ledger in a private copy of the committed tree. The fixture manifest pins native execution at optimization levels 0 and 2.

```sh
w=$PWD/target/exp/c131-format-writer
mkdir -p "$w/replay"
git archive HEAD | tar -xf - -C "$w/replay"
(
  cd "$w/replay"
  for mode in regenerate verify; do
    env -u BASH_ENV scripts/run-memory-bounded.sh --limit-mib 2048 \
      --timeout-seconds 1200 --report "$w/$mode.mem" -- \
      env -u BASH_ENV scripts/verify-stdlib-proof-ledger.sh "--$mode" \
      > "$w/$mode.log" 2>&1 || exit
  done
)
```

## Import recipe

The prefix of `tests/integration/format_json_audit_record.tl` through the generated import is the fragment. It contains two imports, one local three-field declaration and one specialization. Keeping the type local preserves the exact nominal type used in the executable fixture. Prepend the fragment to the expanded producer's root, retaining its original entry point. The following constructs the reviewed input in scratch.

```sh
d=target/exp/format-json-review
mkdir -p "$d"
sed -n '1,/as audit_json_record)/p' tests/integration/format_json_audit_record.tl > "$d/imports.tl"
cat "$d/imports.tl" tools/stdlib-safety-audit/roots.tl > "$d/combined.tl"
```

The expanded root was taken from `97ae18f63` and the stdlib checkout from `036492bc7`. The expanded root alone contains the format owners but lacks JSON and the serializer. The observer checked the combined input for all 64 flag combinations on each of the Linux and Windows x86-64 targets. Equal event streams mapped to the same 32 representatives as in the original matrix. The 52,329-line union occupied 4,266,797 bytes. The local observation and graph run took 344 seconds and peaked at 205,520,896 bytes. These measurements cover the producer tools.

## Initially checked owners

Counts are unique owner keys. The checked, recorded and omitted counts below apply independently to **each target**. The JSON source row excludes declarations attributed to the vector generator.

| Declaration group | Checked | Recorded | Omitted | Recorded owner/risk pairs |
| --- | ---: | ---: | ---: | ---: |
| `stdlib.format` | 193 | 70 | 123 | 188 |
| `stdlib.format_writer_core` | 24 | 19 | 5 | 54 |
| `stdlib.json` source | 168 | 98 | 70 | 257 |
| `stdlib.serialize` source | 21 | 21 | 0 | 56 |
| Generated record serializer and JSON aliases | 9 | 9 | 0 | 25 |
| Generated `Json` and `JsonMember` vector families (#7466) | 30 | 0 | 30 | 0 |

The 208 source owners include 51 macros. All 26 declarations with checked unsafe effect in the four named source modules have caller obligations. The real verifier accepted the shard for the combined union and for each representative graph. The 89 format and writer rows also passed against every original representative. Duplicating a contract, duplicating an owner/risk pair and substituting an absent generated owner each produced the corresponding verifier rejection. Supplying the full shard with the original union also failed at the missing generated owner.

Seven record declarations carry generator `stdlib.serialize/serialize` and items `Result`, `is-ok?`, `value-or`, `error-or`, `encode-ref`, `encode` and `decode`. Two carry `stdlib.json/extra-decls` and items `to-json` and `from-json`. All nine qualified names use `stdlib.serialize.generated.stdlib.json.struct_0_15_AuditJsonRecord`. The compiler's full (owner, generator, item, specialization) tuples matched byte for byte between both standalone fixture targets and every combined representative. A scratch edit to just the specialization metadata kept the qualified owner and passed the row checker. Comparing all four tuple fields to the independent fixture detected the drift. The exact-line evidence resolver also rejected a stale fixture anchor. Expansion paths and spans can differ. The tuple can be extracted from a representative graph with the following command.

```sh
awk -F '\t' '$1=="decl" && ($8=="stdlib.serialize/serialize" || $8=="stdlib.json/extra-decls") {print $2 "\t" $8 "\t" $9 "\t" $10}' "$graph"
```

The proposed surface policy at `876302bda` labels 68 direct owner/operation pairs unsafe on either target among the recorded owners. Reachability yields 648 owner/operation pairs on Linux and 653 on Windows. The figures are stable across each target's configurations. For example, `format-debug-write-code!` directly uses `surface:ptr-offset` and `surface:ptr-write!`. The address renderer passes integer bits to `format-u64-radix-core`, whose output construction reaches those operations, `surface:ptr-cast` and `surface:string-from-bytes`. The non-dereference obligation concerns the displayed pointee and requires inspection of the pointer conversion and its callers. Exact edges and operation IDs stay in the producer graph.

In that review, twenty-eight recorded owners had a blocked call closure on each target, including the five generated encode/decode entry points and aliases. The original join lacked policy entries for `surface:string.eq`, `surface:string.string-length` and `surface:string.string-ref`. An unassessed operation such as the generated decoder's `surface:__tl_array-set!` still needs its own review.

## Evidence and outstanding contracts

- **Format.** The byte fixture checks the null-pointer spelling, escaped quote and newline, empty quoted output, and a field with truncation followed by padding. The pointer branch of `format-value-resolved` converts a pointer value to bits. Its borrowed branch first loads the pointer from its slot. Proving all expansions preserve that distinction requires the caller's checked types and generated operations. The Debug count and write passes share a byte classifier. Each reachable raw writer still needs its cursor increment, full destination extent and agreement with the count pass established. The float paths also require source-width rounding, limb capacity, extreme exponent and checked output-length evidence.
- **Callbacks.** Format registers a scoped cell under its writer's nominal key and uses a generation-tagged exclusive lease. The capability fixture has observations for reuse, key mismatch, contention and teardown. Correctness still depends on stable cell storage, initialization of registry tables, generation arithmetic, synchronized state transitions, release pairing, and preserving the first callback failure. The retained-argument fixture checks evaluation count and replay. It cannot certify every renderer signature, captured borrow or user hook.
- **JSON.** `checked-live-prefix-length` guards public sequence lengths. Cons and concat also check the increased count and typed byte size. The sequence tests distinguish logical prefixes from spare capacity and exercise owned lookups. The parser needs checked offsets, monotone cursor progress and bounds on recursive work. The composite pre-scan supplies an initial capacity estimate. The full parser validates the input. Number validation, narrowing, surrogate pairing, duplicate-key lookup and copying into the active arena have distinct obligations. In particular, rendering a public `JsonNumber` copies its supplied spelling verbatim.
- **Serializer.** The fixture requires an exact object spelling, parses the resulting bytes and checks the signed field, both boolean positions and both fixed-array elements. Checked calls connect `to-json` to `encode`, `encode` to `encode-ref` and `from-json` to `decode`. Decode reaches the member and array count/lookups and `number-owned->i64`. The fixed-array template compares lengths and writes each decoded element by index. The evidence leaves failure-path construction, hook effects and ownership open. Enum, dynamic-array, nested nominal and other strategy specializations need their own generated identities. Existing fixtures named for those shapes supply template evidence only.
- **Execution.** Both new fixtures returned 42 on Linux against source and embedded stdlib, and passed Windows-target checking on Linux. Native Windows execution, generated source/native-TLCI identity parity across supported shapes, repeated hosted checks, and parse/render latency and allocation measurements remain open.

## Initial review omissions

Format has 64 omitted functions, 38 macros, 14 structs, three enums and four values. Writer core has five omitted values. JSON has 52 omitted source functions (45 named `stdlib-inline-test-*`), 14 enums, three structs and one value. Of the 45 helper functions, 36 reach an observed unsafe surface operation. The two generated JSON vector specializations each add 12 functions, two macros and one struct. Their `copy-range!`, `grow` and `push-ref!` reach observed unsafe operations. The collection family owns their contracts. All four source modules' other owners reaching a currently classified unsafe operation have rows here. Unresolved, conditional and unassessed operations limit that census.

For the exact omitted keys, run this against the combined graph with the reviewed shard as the first input.

```sh
awk -F '\t' 'NR==FNR {covered[$1]=1; next}
  $1=="decl" && !($2 in covered) &&
  ($4 ~ /^stdlib\/(format|format_writer_core|json|serialize)\.tl$/ ||
   $8=="stdlib.serialize/serialize" || $8=="stdlib.json/extra-decls") {print $2}' \
  tools/stdlib-safety-audit/rows.d/format-json-serialize.tsv "$graph" | LC_ALL=C sort -u
```

Five further codec modules assigned to #7467 were absent from the initial closure. They are `stdlib/net/ip.tl`, `stdlib/net/http_types.tl`, `stdlib/net/http_head_codec.tl`, `stdlib/net/http_trailer.tl` and `stdlib/net/http_trailer_policy.tl`. The current checked roots include the record import. See [the additional codec review](codec-caller-result-review.md) for the later root additions and their open obligations.
