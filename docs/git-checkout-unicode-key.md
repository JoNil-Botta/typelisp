# Git checkout Unicode comparison keys

`stdlib.git_checkout_unicode_key.key` accepts a borrowed UTF-8 component and
`Limits(max-input-bytes, max-intermediate-scalars, max-output-bytes)`. It
returns `Key(String)` or `Error(KeyError)`. Compare the key's length and bytes
for collision detection and keep the original Git bytes for materialization.
The same key for distinct spellings is grounds for rejecting a portable
checkout. Filename separators, reserved names, and other checkout policy
belong to the caller.

The transform uses pinned Unicode 17.0.0 scalar data. It concatenates the
`NFKC_CF` mappings and applies NFC to the entire sequence, including
composition across mapping boundaries. Default ignorables may disappear,
leaving an empty key. Unassigned scalars and noncharacters are rejected.
Private-use scalars, controls, and punctuation are accepted at this layer.
Results depend only on the input bytes and supplied limits, independent of
host locale, code page, filesystem, and Unicode libraries.

## Limits and byte offsets

- Input admission and scalar policy checks run in input byte order. The
  input limit stops decoding before any byte beyond the limit. A limit that
  cuts a scalar reports that scalar's starting byte. A malformed sequence
  conclusively detected inside the limit preserves the UTF-8 decoder's kind,
  sequence start, and failure offset. The failure offset can equal the input
  length for truncated input.
- Noncharacter and unassigned errors point to the source scalar's first
  byte. Noncharacter classification takes precedence when both apply.
- The intermediate limit counts the fully canonically decomposed mapped
  scalars before ordering and composition. An excess reports the start of
  the original scalar whose expansion crossed the limit.
- The output limit counts the final UTF-8 width of each surviving scalar
  in source admission order. A composite charges its entire width to its
  starter. Absorbed marks contribute zero. For example, U+0301 followed
  by U+0F73 charges two bytes to offset 0 and six to offset 2, although
  NFC emits the six Tibetan bytes first. A six-byte cap fails at offset 2.
- When decoding, policy, or admission fails, the complete scalars before
  that failure determine the NFC prefix. An earlier output excess takes
  precedence. A partially admitted expansion contributes nothing, so its
  admission error wins at the same source position. On success NFC covers
  the whole input, allowing composition across source boundaries.
- Negative limits report size overflow at offset zero. Storage ceiling
  failures report the original offset for the attempted admission. Actual
  allocation failures follow TypeLisp's arena allocator behavior.

Temporary storage is reclaimed before returning. The live intermediate
buffer starts with zero slots and grows geometrically within the intermediate limit. Stable CCC
ordering visits each run a constant number of times using at most 256
buckets and a reusable scratch buffer. Decomposition uses a fixed pending
stack. Composition is one forward pass that compacts the buffer, and UTF-8
output storage is sized after checking the entire composed key. On output
excess, a linear scan uses one index per admitted leaf to recover the
first over-budget source offset. The returned
string lives in the caller's active arena. Its payload allocation is bounded
by the byte limit, with the usual string terminator and allocator overhead.

## Offline conformance

The native integration case `git_checkout_unicode_key` reuses the hash-checked
inputs from [the Unicode 17 scalar tables](git-checkout-unicode17.md). It
compares NFC against all five columns of the 20,034 normalization vectors,
uses source `NFKC_CF` mappings as the mapped input oracle, and exercises every
scalar value against source assignment and noncharacter records. It also
checks idempotence for every accepted scalar key. The single-scalar tests
enforce a decomposition bound of six intermediate scalars per original
UTF-8 byte. Decompositions concatenate before ordering, so a 255-byte name
requires at most 1,530 intermediate scalars.

Both native CI hosts run the same byte oracles, including exact budget and
offset cases, varied slice alignment and arena history, and long equal and
descending combining-class runs. The test repeats the stress cases at two
sizes with exact byte oracles and no timing-dependent assertions.
