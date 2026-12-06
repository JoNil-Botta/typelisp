# Bounded raw DEFLATE and zlib encoding adapters

Import `stdlib.compress.zlib` for `encode-push!` and `encode-pull!`.
Construct an encoder with [raw](deflate.md#streaming-and-finish) or
[zlib](zlib.md#encoding) options and limits. For each call, pass its
mutable borrow as `zlib.RawEncodeMember (&mut raw)` or
`zlib.ZlibEncodeMember (&mut framed)`. Keep the encoder across calls.
The block mode, dictionary and budgets come from its constructor.
Input and output splits preserve the bytes of a one-shot encode with the
same options and input.

Each `EncodeAdapterStep` reports `consumed` source bytes, `produced`
compressed bytes and `transferred` bytes moved by the callback.
Push transfers compressed bytes to the writer. Pull transfers input bytes
from the reader. These counts can differ on any call.

| Status | Caller action |
| --- | --- |
| `EncodeAdvanced` | Apply the counts and drive another step when ready. At least one count is positive. |
| `EncodeInputNeeded` | For push, supply more input or finish the member. |
| `EncodeOutputNeeded` | For pull, take the produced prefix and supply more output space. |
| `EncodeReaderBlocked`, `EncodeWriterBlocked` | Apply the counts and return to the readiness loop. |
| `EncodeSourceEof` | Pull latched EOF. Continue with the same cursor to emit the final block and, for zlib, the Adler-32 trailer. |
| `EncodeMemberDone` | The member is complete. For push, the writer has accepted the final bytes. For pull, take any last produced prefix. |
| `EncodeCodecFailed` | Inspect the encoder error and cumulative offsets. Discard or roll back the incomplete member. |
| `EncodeReaderFailed`, `EncodeWriterFailed` | Handle the numeric I/O failure. The failed callback transfers zero bytes. Apply any codec progress reported by the call. |
| `EncodeCanceled` | The cancellation flag was set at entry. The call leaves the encoder and cursors alone. Drop the job arena to abandon the encoder or keep its state and staging to resume. |
| `EncodeInvalidStaging`, `EncodeInvalidReadCount`, `EncodeInvalidWriteCount` | Correct the staging range or the callback. A progress count must be between 1 and the offered length. |

Callbacks use the same `DecodeRead` and `DecodeWrite` transfer contract as
the [decoding adapters](decode-adapters.md). They receive a nonempty
borrowed transfer view and perform at most one synchronous attempt.
The caller owns handles, buffers, cursors and arenas, and controls
readiness waits and cancellation checks. Use finite or nonblocking
attempts when cancellation must be responsive.

## Push input to a short writer

Provide a nonempty mutable output staging buffer and start `pending`
at `(zlib.DecodeRange 0 0)`. Pass `finish?` on the last chunk or a
subsequent empty chunk. Keep the unconsumed suffix and repeat its finish
flag until the encoder accepts it. This lets a finishing chunk span
multiple adapter calls. Full DEFLATE blocks are emitted independently of
the caller's chunk boundaries.

When pending bytes exist, a call makes one write attempt and leaves the
encoder untouched. Use `transferred` to advance the destination.
The unwritten prefix of the member remains in the same staging buffer
at `pending.start .. pending.end`. A codec failure can also report a
produced prefix in staging for inspection. That prefix is never queued.

## Pull output from a short reader

Provide a nonempty mutable input staging buffer and start its cursor at
`(zlib.DecodeInput (zlib.DecodeRange 0 0) false)`. Use a reader bounded to
this member's source data, or initialize the cursor over a prefilled
range with `eof` set. The adapter refills only after the encoder requests
input and exhausts the staged range. Apply `transferred` to the reader's
cursor and consume the `produced` prefix before the next call, including
on an I/O stop. An empty output view leaves the input, encoder and reader
untouched.

## Run the workflows

Encode a file to a new private staging path and decode the resulting
member to another unused staging path.

```sh
typelisp run docs/encode_file.tl -- input.bin member.staging
typelisp run docs/decode_file.tl -- member.staging output.staging
```

The [encoder example](encode_file.tl) uses reusable 8 KiB pending,
staging and output buffers, a bounded scratch read, and the default
encoder budgets. Its reader copies the unread pending bytes passed as the
extra view, since a callback cannot capture a borrowed `io.FileHandle`. The examples
own both file handles and keep their staging file only after codec
completion and successful close. They return 2 for usage or open
failure, 3 for a transform or close failure and 4 if removal fails.

The [injected short-I/O workflow](../tests/integration/stdlib_codec_workflow.tl)
runs push and pull against memory slices and scripts I/O stops. It
compares adapter output with the one-shot encoders and feeds it through
the decoding adapters. Its adjacent-member example retains the pull
cursor across decoders, and commits only after the zlib checksum and
expected uncompressed length pass. It also exercises checksum and
length rejection after tentative delivery. Run it from the checkout.

```sh
typelisp run tests/integration/stdlib_codec_workflow.tl --stdlib-root stdlib
```

The workflow exits 42 on success. Its manifest runs it on Linux and
Windows at each of O0, O1 and O2.

## Bounds

The adapters allocate no storage and retain no borrowed views. Push
drains at most one staging buffer and pull reads ahead by at most one
staging buffer. Each successful callback moves at least one byte.
Overall I/O work depends on the callback and the caller's retry policy.
The [encoder workspace and work limits](deflate.md#encoder-budgets)
apply across any chunk size. After an interrupted or failed job,
end or reset its arena to release codec-owned storage. Keep caller
resources that must survive in an enclosing arena.
