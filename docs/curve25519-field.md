# Internal Curve25519 field kernel

The modulus is $p = 2^{255}-19$. Digit $i$ has weight $2^{e_i}$,
where the offsets are 0, 26, 51, 77, 102, 128, 153, 179, 204 and 230.
Write $R_i = 2^{26-(i\bmod 2)}$, $M_i=R_i-1$, and let $P_i=M_i$
except for $P_0=M_0-18$. A tight digit is at most $M_i$. A loose
digit is at most $4R_i-1$. These unsigned bounds apply independently
to every position, including the last.

| Operation | Inputs | Output | Maximum digit or intermediate |
|---|---|---|---|
| Add | tight, tight | loose | $2M_i$ |
| Subtract | tight, tight | loose | $M_i+2P_i$, minimum $2P_i-M_i\ge0$ |
| Negate | tight | loose | $2P_i$, minimum $2P_i-M_i\ge0$ |
| Carry | loose | tight | Three carry sweeps, output at most $M_i$ |
| Multiply, square | tight, tight or tight | tight | Ten products per column, maxima below |
| Multiply by 121665 | tight | tight | $121665M_i$ before the same carry sweeps |
| Freeze, encode | tight | tight in [0,p), or 32 bytes | $M_0+19$ for the first digit, then at most $R_i$ |
| Decode canonical | exactly 32 bytes | tight and admission mask | Masked-off failure yields zero, success at most p−1 |
| Decode RFC 7748 | exactly 32 bytes | tight | Ignore bit 255, then freeze |
| Equal, zero, parity | tight | mask | Freeze first, OR-reduce all ten digits for equal and zero |
| Select, swap | tight digits, all-zero/all-one mask | tight digits | Bit selection preserves $M_i$ |
| Invert or zero | tight | tight, nonzero mask | Shared power chain, three squares, multiplication by the cube |
| Square-root ratio | tight numerator and denominator | tight, success mask | Shared power chain, fixed checks and masked even-root selection |

## Product and carry bounds

For each ordered pair $(j,k)$, column $i=(j+k)\bmod10$ receives one
product. Its coefficient is 19 if the index wraps, otherwise 1, doubled
if both indices are odd. This follows by subtracting the destination bit
offset from the sum of source bit offsets and folding $2^{255}=19$.
Square uses the same ten ordered products per column. All terms are
nonnegative, so simultaneous maximum digits give the exact maximum sum.

| Column | Coefficients 1 / 2 / 19 / 38 (counts) | Maximum sum before carry | Maximum outgoing carry on first sweep |
|---:|:---:|---:|---:|
| 0 | 1 / 0 / 4 / 5 | 560698130522177803 | 8355053224 |
| 1 | 2 / 0 / 8 / 0 | 346777155805380762 | 10334764842 |
| 2 | 2 / 1 / 3 / 4 | 439100945415012565 | 6543114121 |
| 3 | 4 / 0 / 6 / 0 | 265712366136590454 | 7918845792 |
| 4 | 3 / 2 / 2 / 3 | 317503760307847327 | 4731174829 |
| 5 | 6 / 0 / 4 / 0 | 184647576467800146 | 5502926742 |
| 6 | 4 / 3 / 1 / 2 | 195906575200682089 | 2919235537 |
| 7 | 8 / 0 / 2 / 0 | 103582786799009838 | 3087007692 |
| 8 | 5 / 4 / 0 / 1 | 74309390093516851 | 1107296245 |
| 9 | 10 / 0 / 0 / 0 | 22517997130219530 | 671088642 |

Each sweep shifts its incoming digit plus carry right by the digit width
and retains the low digit. After the first sweep all digits fit, apart
from adding at most $19\cdot671088642$ to digit zero. The resulting
integer fits below $2^{255}+2^{34}$. The second sweep can therefore wrap
at most once. If it wraps, the residue before adding 19 is below $2^{34}$,
so the third sweep cannot wrap. If it does not wrap, all digits already
fit. This also covers the smaller loose and small-product bounds. Freeze
computes the carry out of adding 19, then adds 19 times that bit and drops
bit 255. This maps exactly the 19 representatives at or above p to 0..18.

The common power is $z=x^{2^{252}-3}$. Starting with five one-bits,
the chain doubles or concatenates fixed blocks to obtain runs of 10,
20, 40, 50, 100, 200 and 250 one-bits, then squares twice and multiplies
by x. Inversion computes $z^8 x^3$ and masks every result digit with the
nonzero mask, so both tight representations of zero return ten zero digits. Square-root ratio computes
$r=uv^3(uv^7)^{(p-5)/8}$, compares $vr^2$ with both $u$ and
$-u$, conditionally multiplies by the fixed square root of −1, and
selects the even sign. A zero denominator or a failed pair of comparisons
selects zero. All choices use the secret module's word masks. See
[RFC 7748 §5](https://www.rfc-editor.org/rfc/rfc7748#section-5) and
[RFC 8032 §5.1.3](https://www.rfc-editor.org/rfc/rfc8032#section-5.1.3).

## Workspace and alias contract

Both adapters call the same kernel. The secret adapter checks that bytes
0..63 are initialized in one live owner and that its capacity covers 1136
bytes. Bytes 0..31 and 32..63 are the two input encodings. Bytes 64..95
hold the output encoding. The caller publishes the output length after
success. Public-data callbacks receive the identical layout on the stack.
The next 90 words are reserved by arithmetic and the next 30 words hold
the callback's tight left, right and result operands. A dedicated ten-word
loose destination follows them. Every operand begins at
an aligned fixed offset. The unsafe callback keeps pointers within these
ranges, and their lifetime ends on return. The adapter initializes these four operand
slots to zero before exposing their handles, even if the owner previously
contained arbitrary bytes.

All partially overlapping ranges are forbidden. Encoded byte ranges and
arithmetic operands are disjoint. A tight destination may coincide exactly
with either tight input, including for product, square, inversion, root,
freeze and select. Swapping a slot with itself is permitted. Add, subtract and negate write the dedicated
loose slot. Carry can write the tight result back to either original input.
Only the internal negation scratch in the root schedule carries in place. Internal power
and product scratch must remain disjoint from external operands.

On normal callback return the adapter volatile-wipes all 130 work words and
calls the crypto stack scrubber to reclaim retired frames. The byte ranges
remain in the owner for the caller. Owner cleanup wipes its full capacity.
Stack reclamation has the target-specific limits documented in
[crypto_stack_scrub.tl](../stdlib/crypto_stack_scrub.tl). Arbitrary callback
frames, registers, caches, fatal exits and host memory copies have no
language-level erasure guarantee.

`with-public-field-wide!` serves public callers that need more than three
operands. Its zeroed stack array holds the same 142-word layout followed by
24 further tight operands at work words 130 through 369. The callback
receives the workspace, a borrowed array of those 24 handles and the
caller's borrowed `&mut bytes` context, but no codec ranges. On return
the adapter wipes all 370 work words and runs the stack scrubber.

`with-secret-field-wide!` provides the same 24 extra operands inside one
live `SecretBytes` owner, for the Ed25519 signer's secret fixed-base
multiplication. The first `secret-wide-bytes` (3,056) bytes hold the
382-word layout. The caller's `payload` bytes follow, and their layout and
wipe belong to the caller. The adapter checks that the whole range is
initialized and writable, zeroes the 280 operand and slot words, and calls
the callback with the workspace, the handles and a pointer to the payload.
It then volatile-wipes all 370 work and slot words and scrubs the retired
stack.

## Verification

Module tests exercise all ordered basis products, exact maximum sums,
loose maxima and carry boundaries. The native integration fixture reads
88 records of 389 bytes. The original expectations came from Python
arbitrary-precision integers and modular exponentiation. The 5,632-byte
input file freezes the original 88 pairs, including the 19 noncanonical
values and their high-bit aliases, limb boundaries, and the random inputs
from seed 7383. An independent TypeLisp oracle recomputes every output
with 32 base-256 digits, schoolbook multiplication, and binary
exponentiation. It uses three carry sweeps, at most 255 iterations per
exponent, and a 34,232-byte output buffer. To reproduce the corpus from
the repository root, build and run the oracle and compare its output:

```sh
mkdir -p target/exp/field
target/stage0/typelisp build tests/fixtures/curve25519/generate.tl --stdlib-root stdlib -o target/exp/field/generate
target/exp/field/generate target/exp/field/replay.bin
cmp target/exp/field/replay.bin tests/integration/curve25519_vectors.bin
```

Add each reviewed production importer's path to
`tests/fixtures/curve25519/importers.expected`.
The gate checks qualified field members and single-item imports against
the adapter API. The original workspace exposes tight operands through
`left`, `right` and `result-slot`, at word offsets 90, 100 and 110. The loose operand
starts at word 120. The kernel constructs its scratch
handles at literal offsets within the first 90 words.

The safety fixtures require separate canonical admission, reject its construction
outside the module, and reject loose operands for square and 31- or
33-byte codec inputs.

The no-entry x86-64 fixture retains individual function bodies even when a
consumer inlines them. At opt1 and opt2 the checker propagates secret-data
taint from operand loads and mask arguments through registers, spills and
control-flow joins. If a body forms a stack address, an indirect store or
call taints its entire frame. Calls to field helpers that form stack addresses
require a new audit. The checker verifies memory addresses, conditional branches,
shift counts and the public parameters of direct calls. Unknown
instructions and callees in the audited bodies fail the check. The same
walk bounds retired field frames along each direct kernel call chain.
The adapter shape requires the callback, a 130-word wipe, and the tree
scrubber in that order. Each protocol consumer must include its callback
frame when checking the depth against the scrubber’s covered interval. The check
covers the current Linux and Windows machine schedules. It does not model
processor timing, speculation, fault leakage or future protocol callers.

The reviewed X25519 importer also uses `with-secret-field-quad!`. It validates
64 initialized codec bytes and 1,456 bytes of capacity, then lends the callback
an array of four additional tight handles. Their ten-word ranges start at work
offsets 130, 140, 150 and 160. The callback receives the original three codecs
and workspace as in `with-secret-field!`. The adapter zeroes the 80 operand
words before calling it, then volatile-wipes all 170 work words and scrubs the
retired stack. Only the handles have public stack storage. Their digits remain
in the borrowed secret owner. The Ed25519 signer uses `with-secret-field-wide!` in the same way. Its
adapter shape is pinned in `tests/codegen/asm-shape.d/ed25519-sign.cases`,
and `tests/public-tools/ed25519-flow.sh` bounds its callback frames, and the
signer's other retired trees, against the scrubber.
