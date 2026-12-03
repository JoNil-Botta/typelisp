# Bounded raw DEFLATE

`(import stdlib.compress.deflate)` provides the raw format in [RFC 1951](https://www.rfc-editor.org/rfc/rfc1951.html). It supports stored, fixed-Huffman and dynamic-Huffman blocks, overlapping matches and history across blocks. Use the [zlib module](zlib.md) for RFC 1950 framing.

For incremental decoding over short reads and writes, see the [bounded I/O adapters](decode-adapters.md).

[`examples/deflate_decode.tl`](../examples/deflate_decode.tl) decodes a stored member and preserves its trailing `TAIL` bytes. Both it and the conformance corpus run natively on Linux and Windows at optimization levels 0, 1 and 2.

## One-shot use

```typelisp
(import stdlib.compress.deflate)
(import stdlib.byte_buf)

(define (main) : i64
  (let
    [input : byte_buf.ByteBuf
      (byte_buf.push (byte_buf.push (byte_buf.new) (cast 3 : u8)) (cast 0 : u8))]
    [limits : deflate.DeflateLimits (deflate.default-limits)]
    (match (deflate.decode (byte_buf.as-bytes (& input)) (& limits))
      [(deflate.DeflateDecodeOk decoded)
        (if (= decoded.consumed 2) 42 1)]
      [(deflate.DeflateDecodeErr _) 1])))
```

`DeflateDecoded.bytes` is an owned `byte_buf.ByteBuf`. `consumed` is the compressed member's byte length, including its last partially used byte but excluding any following container bytes. Output remains binary; text conversion is an explicit caller decision.

`decode` loops over the same engine as the incremental API. Its output backing capacity never exceeds `max-output`. Geometric growth can retain retired arrays until the owning arena is dropped; their combined capacity is less than three times that limit. The decoder's history backing (`window-bytes`, 32 KiB by default) also stays in the caller's arena until it is dropped. No decoded-size field controls an allocation.

## Incremental use

`decoder-new (& limits)` returns `DeflateNewOk Decoder` or `DeflateNewErr DeflateError`. Construct the decoder in the arena that should own its history and workspace. No chunk is retained.

`step! (&mut decoder) input output eof` takes immutable borrowed `bytes` and a caller-owned mutable `bytes` view. Use `byte_buf.as-bytes`, `as-mut-bytes`, and their slice-view helpers. A buffer created with `byte_buf.from-array` has its whole array live, which is useful for a reusable output chunk. The returned `DeflateStep` contains per-call `consumed`, `produced` and `status`. Process only that output prefix; offer the unconsumed input suffix on the next call.

- `NeedInput`: another input byte is necessary. Supply a new chunk, retaining any unconsumed suffix.
- `NeedOutput`: a literal or match byte is pending. Drain the produced prefix and provide output space.
- `Done`: one complete member ended. Keep the unused input suffix for the container.
- `Error error`: decoding failed. Already produced output is partial and must not be treated as a successful member.

Set `eof` when no input follows the offered chunk. After `NeedOutput`, continue with its unconsumed suffix and the same final-chunk promise. A required byte missing at explicit EOF produces `Truncated`, never `NeedInput`. The flag does not force consumption of a trailing container suffix.

An empty call can progress using buffered bits or pending output. Otherwise it needs input. Zero output capacity can parse metadata and complete an empty member; a pending output byte gives `NeedOutput`. If that byte violates a limit, the typed limit failure takes precedence. Repeated terminal calls produce zero counts and repeat their terminal status. After an error, the first error kind and offsets remain sticky even if forged public fields caused the failure; active workspace validation never replaces the saved error. Callers must not mutate decoder fields between calls. No automatic reset or next-member decoding occurs.

`decoder-reset! (&mut decoder) (& limits)` prepares a decoder that reported `Done` for another member, returning `DeflateResetOk` or `DeflateResetErr error`. It checks the limits and initial work exactly as `decoder-new` does and leaves the same state, but keeps the history allocation, so `limits.window-bytes` must equal the decoder's window (`InvalidLimits` otherwise). The old history bytes are never reachable. A decoder that has not completed is rejected with `InvalidState`. A rejection changes nothing and allocates nothing.

## Containers and preset history

`decoder-prime! (&mut decoder) prefix dictionary` prepares a fresh decoder, before its first `step!`, for a containing format such as [zlib](zlib.md):

- `prefix` counts container bytes already accepted, such as a header. They count toward `max-input`, ratio credit and work, so one budget covers the whole container member.
- The last `window-bytes` bytes of `dictionary` become history that references may reach, as for RFC 1950 preset dictionaries. A reference may reach back over emitted output plus that preset; anything earlier is `InvalidDistance`.
- Priming charges one work unit per prefix byte and per dictionary byte, all at once and before any copy.
- It returns false without change for a decoder that has already started. It also returns false, with a sticky `InputLimit` or `WorkLimit`, when a limit is exceeded. Such a failure leaves the input and work counters unchanged, so a container that still holds its prefix bytes counts each byte exactly once. Its reported input position is the number of prefix bytes within `max-input`.

Only a byte needed for the current field or Huffman symbol is accepted. Stored-block alignment and final-byte padding discard the remaining bits of the current byte, with no requirement that they be zero. No speculative look-ahead consumes a following container byte.

## Limits and work

`DeflateLimits` fields are all nonnegative signed 64-bit bounds:

| Field | Meaning |
|---|---|
| `max-input` | Total member bytes accepted, including the partially used final byte. |
| `max-output` | Total decoded bytes emitted. |
| `window-bytes` | Retained history capacity, from 0 through 32768. |
| `max-work` | Cumulative semantic work budget, including initialization. |
| `ratio` | Maximum additional output per accepted input byte. |
| `startup-bytes` | Output allowance before ratio accounting requires input credit. |

Defaults are 64 MiB input, 256 MiB output, 32768 history bytes, 2147483647 work units, ratio 1024 and startup allowance 1024. This is a deliberate bomb-protection policy: legitimate DEFLATE streams can approach roughly 1032:1 and exceed the default ratio. Such a stream returns typed `RatioLimit` with cumulative accepted-input and emitted-output byte offsets, rather than a malformed-input error. Callers decoding trusted or highly compressible data, such as a native Git client, must explicitly raise `ratio` (for example to 1032) while retaining suitable input, output and work bounds. Applications should choose limits for their workload. A smaller history window can decode literals/stored bytes and nearby references; a valid reference outside it fails with `WindowLimit`. References before the beginning of decoded output fail with `InvalidDistance`.

Every emission must satisfy `total-output <= startup-bytes + ratio * total-input`. The engine caches a saturated output threshold for the current call and refreshes it when accepted input changes. Division and subtraction establish that multiplication cannot overflow. Accounting is cumulative across chunks and blocks. Ratio zero permits only the startup allowance.

Stored bytes and matches copy in bounded runs. Forward match copying preserves overlap and history-ring wrap. Runs stop within the available input, output, work and ratio budgets; the boundary byte follows the same scalar checks as before. In particular, a stored byte can already have been accepted when output backpressure or a limit prevents its emission. This preserves exact consumed/produced counts, failure positions and partial-bit work at every chunk split. No run allocates storage.

Work charges are independent of input/output chunk splitting:

- Initialization: 721 fixed workspace cells plus `window-bytes`, charged before allocation.
- Priming: 1 unit per container prefix byte and per dictionary byte.
- Each accepted input byte: 1 unit; each consumed bit: 1 unit.
- Each emitted byte: 1 unit.
- Fixed alphabet preparation: 1054 units once per decoder, immediately before its first fixed block. Later fixed blocks use the same immutable RFC count/symbol mapping, including after dynamic blocks; they allocate and rebuild nothing.
- Dynamic preparation: 19 units to clear the code-length workspace, 85 to build its tree, 1 per materialized combined alphabet length, and `94 + 2 * (literal-count + distance-count)` to build the final trees.

Charges precede the corresponding bounded action. A suspended attempt, repeated empty call or terminal call adds no semantic work. Empty blocks still consume charged header bits, so an empty-block chain cannot evade the limit. These units bound decoder actions, not elapsed time or machine instructions. Each call also has fixed bounded argument/state validation overhead.

The once-per-decoder fixed charge is the work-accounting change authorized by issue #9531. Previously each fixed block cost another 1054 units to rebuild its tables. The constant mapping removes that work, so repeated fixed blocks can now complete under budgets that previously returned `WorkLimit`. With the full default window, two empty fixed blocks consume exactly 34566 units (formerly 35620); 34565 fails. A single empty fixed block still consumes 34555. The first preparation charge remains conservative; subsequent constant mapping and block selection take bounded work covered by the unchanged input/bit charges. Dynamic preparation charges and all accepted-byte, consumed-bit and emitted-byte charges are unchanged. Stored data therefore still costs 10 units per byte: 1 accepted byte, 8 bits and 1 emission.

Work units are not a uniform instruction estimate. The original opt2 measurement fixtures used about 109 instructions per unit for fixed blocks, 105 for stored and 13 for dynamic, including decoder initialization. Run copying changes those ratios substantially: instructions per unit must be measured for the implementation and workload rather than inferred from the budget. `max-work` provides deterministic, split-independent bounds on algorithmic actions; it is not a time or instruction quota.

The decoder embeds 721 fixed integer workspace slots and owns a `ByteBuf` history of at most 32768 bytes. Only the history backing storage requires an arena allocation; the fixed tables are part of the decoder value. On Linux x86-64, the full-window backing allocation measures 32784 bytes and the decoder value is 6072 bytes, totaling 38856 bytes of retained decoder storage. The streaming engine performs no further allocation, including table rebuilds and suspended symbols/matches. Drop the owning arena to release its history; caller chunk arenas may be dropped after each call. The conformance tests exercise this separately from dropping a partial decoder.

## Failures and state integrity

`DeflateError.kind` distinguishes `InvalidLimits`, `InvalidState`, `MalformedBlock`, `MalformedTree`, `InvalidCode`, `Truncated`, `ReservedEncoding`, `InvalidDistance`, `Overflow`, and the input/output/window/work/ratio limits. `input` and `output` record cumulative accepted/emitted byte counts at the failure. They are progress positions, not a promise to identify the first offending bit. No payload bytes enter diagnostics.

Tables reject oversubscription, missing end-of-block codes and invalid incomplete trees. Legal single-one-bit-symbol trees and literal-only blocks with an empty distance alphabet are accepted. Dynamic distance alphabets may describe 32 slots; reserved symbols 30/31 are rejected if decoded. The [fixture provenance](../tests/fixtures/deflate/README.md) records that zlib rejects HDIST=32 headers and therefore is not the oracle for that RFC-derived fixture.

[Limit boundary and mutation derivations](deflate-fixtures.md) give the independent work totals, ratio offsets and expected errors used by the conformance tests.

Public state fields are implementation state, not a serialization format. Do not edit them. Safe calls nevertheless validate shapes/scalars and check table-derived indices before use. Forged state cannot introduce unchecked decoder memory access; detected inconsistencies return `InvalidState`. No unsafe decoder helper is exposed through a safe wrapper.

The incremental and one-shot entry-point signatures are unchanged. The implementation state now records whether the active alphabet is fixed and whether its preparation was charged; callers should continue to construct it through `decoder-new`. Functions prefixed `deflate-` are implementation helpers, including the storage-only run helpers, rather than independent decoding entry points.

## Encoding

`deflate.encode input (& options) (& limits)` returns `EncodeOk Encoded` or
`EncodeErr EncodeError`. The success value owns its compressed `ByteBuf` and
reports the number of uncompressed bytes consumed. The one-shot function drives
the same streaming engine as `encoder-step!`.

`default-encode-options` selects `Fixed` with 32768-byte blocks and a
32768-byte history window. Construct `EncodeOptions mode block-bytes
window-bytes` to select `Stored`, `Fixed` or `Dynamic`, set a block size from
1 through 32768, or set a history window from 0 through 32768. A zero window
disables matching. Stored blocks never need history.

- Stored copies the payload and adds five bytes per block.
- Fixed emits the RFC's canonical literal/length and distance codes. It uses
  matches and needs a smaller workspace than dynamic.
- Dynamic counts literal/length and distance symbols and builds canonical
  Huffman codes for each block. Equal weights are ordered by symbol number,
  followed by new nodes in the order they were merged. If a tree exceeds its
  RFC depth limit, the encoder repeatedly halves and rounds up its nonzero
  frequencies until it fits. Code lengths use the RFC's repeat symbols;
  the tree descriptions incur an overhead on short or nearly random blocks.

Fixed and dynamic use greedy longest matches of length 3 through 258. A
three-byte hash chain visits at most 16 positions per token, newest first.
For equal match lengths the nearest position wins. Positions from the
preceding window are searched alongside the current block. The encoder rebuilds
a fixed-size hash table per block. Larger blocks amortize this cost, while
smaller blocks reduce input buffering and the time before output is available.

### Streaming and finish

`encoder-new (& options) (& limits)` constructs an `Encoder` or returns an
`EncoderNewErr EncodeError`. To supply preset history, call
`encoder-new-with-dictionary` with a borrowed dictionary as the last argument.
The encoder copies at most the last `window-bytes` bytes before returning.
Raw DEFLATE carries no dictionary identifier. To decode a raw member that
uses that history, call `decoder-prime!` with prefix zero and the same dictionary
before the first decode step. `encode-with-dictionary` is the one-shot version.

`encoder-step! (&mut encoder) input output finish?` takes a borrowed input
slice and mutable output slice. No call borrows either slice beyond its return
or allocates additional encoder workspace. Read only the first `produced` bytes
of output and resubmit input starting at `consumed`. Use `finish? = true` only
when the supplied chunk ends the stream. On a retry, pass its unconsumed suffix
and keep the same flag, even if the suffix is empty.

- `EncodeNeedInput` means the encoder consumed the offered chunk and can
  accept another chunk or an explicit finish with empty input.
- `EncodeNeedOutput` means compressed bytes are pending. Drain the produced
  prefix and provide output space. A zero-length output slice is allowed.
- `EncodeDone` means the final block and its byte padding were emitted.
- `EncodeFailed error` includes the first error kind and cumulative accepted
  input and emitted output offsets. The emitted prefix is an incomplete member.

Every full block is nonfinal. Finish emits one final block, which is empty if
the input ended on a block boundary or supplied no bytes. This rule makes the
bytes independent of input and output splits. The library treats the encoder
fields as implementation state. Call `encoder-cancel!` to end an active stream
with `EncodeCancelled`. Done and errors are terminal with zero additional
progress on subsequent calls. Drop the owning arena to reclaim workspace.

### Encoder budgets

`EncodeLimits` sets `max-input`, `max-output`, `max-work` and
`max-memory`. Defaults are 64 MiB input, 128 MiB plus 4096 bytes of output,
17179869184 work units and 1 MiB of workspace. All fields must be nonnegative.
`InvalidEncodeOptions` covers invalid limits and block or window sizes.

- Input and output limits count accepted and emitted bytes, respectively.
  The corresponding errors are `EncodeInputLimit` and `EncodeOutputLimit`.
  Dictionary bytes do not count as input.
- Work includes constructor initialization and dictionary copying, byte
  transfers, per-block tokenizing and serialization, hash-table rebuilding,
  checked candidate comparisons and each Huffman tree construction pass.
  Exhaustion produces `EncodeWorkLimit`. Charges count logical operations
  and reserve work for bounded passes. Input and output splitting do not
  add work charges.
- Workspace is checked before allocation and includes the staged block,
  retained history, compressed block, search tables, dynamic token buffer and
  a fixed reserve for scratch and state. For default block and window sizes,
  the budget charge is 69637 bytes in stored mode, 283648 bytes in fixed mode
  and 459776 bytes in dynamic mode. Exhaustion produces `EncodeMemoryLimit`.

The one-shot wrappers also grow their result buffers under `max-output`.
Their retained backing arrays total less than three times that limit as
described for decoding. A stream uses caller-provided output space. For low
memory, keep using a reusable output chunk and drain each produced prefix.

See [encoder fixtures and measurements](deflate-encode-fixtures.md) for the
independent reference vectors and the measured compression and work tradeoffs.
