# Bounded raw DEFLATE and zlib I/O adapters

Import `stdlib.compress.zlib` for `decode-push!` and `decode-pull!`. Construct
a [raw decoder](deflate.md) or [zlib decoder](zlib.md) with caller-selected limits.
On each call, wrap its mutable borrow as `zlib.RawMember (&mut raw)` or
`zlib.ZlibMember (&mut framed)`. The wrapper exists for that call. The same
decoder stays live across requests for input, output, or a dictionary.

Both functions return a `DecodeAdapterStep`. Its `consumed` and `produced` are
the codec's counts for the call, including any progress before a stop.
`transferred` is the number of compressed bytes fetched by pull or decoded
bytes accepted by the writer in push. Use each count for its own cursor.

| Status | Caller action |
| --- | --- |
| `Advanced` | Apply the counts and drive another step when ready. At least one of the counts is positive. |
| `InputNeeded` | For push, supply more compressed input or signal EOF. |
| `OutputNeeded` | For pull, take the produced prefix and supply more output space. An empty output view makes no codec or reader call. |
| `DictionaryNeeded id` | Under `AllowDictionary`, select a dictionary for this identifier and call `zlib.set-dictionary!` on the same decoder before retrying. |
| `ReaderBlocked`, `WriterBlocked` | Apply any counts and return control to the caller's readiness loop. |
| `SourceEof` | The pull reader reported EOF. Apply the counts and drive the decoder again with the same cursor. The codec reports truncation if it needs another byte. |
| `MemberDone` | One member completed. All its pushed output has been accepted. Pull may return a last produced prefix in this call. |
| `RawFailed`, `ZlibFailed` | The engine reports its typed failure with cumulative offsets. Discard or roll back tentative output. |
| `ReaderFailed`, `WriterFailed` | Handle the callback's numeric I/O failure and apply any codec counts. A failed transfer commits zero bytes under the callback contract. |
| `Canceled` | The caller's cancellation flag was set at entry. The call leaves the codec and cursors alone. |
| `InvalidStaging`, `InvalidReadCount`, `InvalidWriteCount` | Fix the buffer range or callback contract. A progress count must be between 1 and the offered length. |

A callback receives a nonempty borrowed view and performs one synchronous
attempt. It may read or write a positive prefix, report backpressure, or
report an error. Only a reader can signal EOF. Borrowed views are valid for
the call. Use a finite or nonblocking attempt when the calling application
needs bounded responsiveness. The caller performs readiness waits and
retries. Sample cancellation before each invocation and after waiting for
readiness. Counts already reported by a completed invocation remain committed.

## Push compressed input to a writer

Provide a nonempty mutable output staging view and initialize its pending
cursor with `(zlib.DecodeRange 0 0)`. Pass the current compressed chunk and
`eof`, which applies at the end of that chunk. Use `consumed` to retain the
rest, including bytes after the member. Use the same staging view and pending
cursor until the job finishes. When output is queued, a call makes only one
writer attempt. It keeps any unwritten tail in place and leaves the codec
untouched. If a call discovers a codec error, its produced prefix is
inspectable in staging for that call and is never queued for writing.

The write callback receives a caller-supplied mutable destination view and
the pending decoded view. For an injected memory sink, pass a bounded slice
of the remaining destination and advance it by `transferred`. For an external
writer captured by value, the destination view can be empty. This short
memory writer accepts at most the length of the caller's supplied slice.

```typelisp
(import stdlib.byte_buf)
(import stdlib.compress.zlib)
(import stdlib.iterator)

(define (write-short
  [destination : (&mut destination bytes)] [pending : (& pending bytes)]) : zlib.DecodeWrite
  (let
    [space (byte_buf.bytes-mut-length destination)]
    [available (byte_buf.bytes-length pending)]
    [count (if (< space available) space available)]
    (if (= count 0)
      zlib.WriteWouldBlock
      (begin
        (for [i (iterator.range 0 count)]
          (byte_buf.bytes-set! destination i (byte_buf.bytes-ref pending i)))
        (zlib.WriteProgress count)))))
```

The [injected stream example and corpus](../tests/integration/stdlib_decode_adapters.tl)
drive this pattern with two-byte writes, one- to three-byte reads, and scripted
backpressure.

## Pull decoded output from a reader

Provide a nonempty mutable input staging view and a `DecodeInput` cursor.
For a fresh staging buffer, start with
`(zlib.DecodeInput (zlib.DecodeRange 0 0) false)`. Each call first processes
staged input and may ask its reader for more after the codec exhausts that
range. Consume the produced prefix of the caller's output view before the
next call, including on a read-side stop. After `MemberDone`, unread fetched
bytes remain in `cursor.range.start .. cursor.range.end`, in the same staging
view. Pass that view and cursor to a fresh decoder for an adjacent member or
hand the suffix back to the container parser.

The reader callback receives a borrowed `reader-input` view supplied by the
caller and a mutable staging view. The extra view allows an injected source
to provide a borrowed slice of its remaining bytes without capturing a
reference in the callback. A callback cannot capture a borrowed
`io.FileHandle`, so a file reader fetches each chunk itself and passes the
unread part as the extra view. Advance that view by `transferred`.

## Bounded file transform

[`docs/decode_file.tl`](decode_file.tl) decodes one zlib member to a new
staging file. Run it with an input path and an unused private staging path.

```sh
typelisp run docs/decode_file.tl -- member.zlib member.staging
```

The example owns both file handles. It reads through a scratch arena that
drops each temporary read into an 8 KiB pending buffer, and its reader
copies the unread pending bytes to an 8 KiB staging buffer. A third 8 KiB
buffer holds output for `io.file-write`. It closes
both handles, keeps the staging file on successful validation and close,
and removes it on recoverable failure. Exit code 4 means cleanup failed and
the caller needs to remove the staging file. Exit code 2 reports a usage or
open failure. This single-member example stops at the first valid trailer.
A container reader should keep the pull cursor and preserve its suffix
instead of closing the input.

## Ownership and bounds

All streamed bytes are tentative until `MemberDone`. If the container declares
an exact uncompressed length, set `max-output` to that length and also compare
the cumulative output length at completion before publishing the result.
A successful Adler-32 comparison detects corruption for the zlib member.

The caller owns handles, decoder, staging views and arenas. The adapter
retains no view and allocates no storage. To abandon a job, discard the
decoder and reclaim its history by ending or resetting its owning arena.
Keep unrelated buffers and handles in the enclosing scope if they must
survive. A caller may also resume after a cancellation checkpoint if it
keeps the state, cursor and pending bytes. After a sink failure whose
underlying I/O may have committed bytes, reconcile that sink or abandon it
before attempting further writes.

The decoder's limits govern member input, output, expansion, history and
codec work across any chunk size. A pull read may fetch ahead of the member
or its input budget by at most one staging buffer, while consumption comes
only from the codec. The adapter does constant bookkeeping per invocation
and makes at most one I/O attempt. Each successful transfer moves at least
one byte. A run with forward progress thus has at most one successful read
per fetched byte and one successful write per accepted byte. The caller
bounds readiness retries and callback work. The codec retains a fixed
workspace and at most 32 KiB of history regardless of the total output.

## Local measurements

A bootstrapped Linux x86-64 compiler built the in-memory harness at
optimization level 2. Each sample decoded 80 independent jobs with 8 KiB
staging and output views. The reader copied at most 4096 bytes per attempt.
The push driver supplied the same input quantum and the sink acknowledged
at most 2048 bytes per attempt. The table uses the median of three samples
and reports uncompressed throughput. File and readiness waits are outside
this measurement.

| Raw member | Output bytes per job | Codec work units per job | Pull MiB/s | Push MiB/s |
| --- | ---: | ---: | ---: | ---: |
| Sixteen stored blocks, seeded xorshift32 payload | 1,048,560 | 10,519,729 | 182 | 367 |
| [Near-maximum-ratio dynamic member](deflate-fixtures.md), ratio cap 1032 | 4,227,073 | 4,298,609 | 306 | 281 |

Both paths allocated 32,768 arena bytes per job, all during decoder
construction. Peak live arena bytes above the harness baseline were 32,768.
After the job arenas were released the retained delta was zero. These counters
exclude the caller's two 8 KiB buffers and the decoder's inline workspace.
The test matrix also checks that a 65,536-byte cap stops the dynamic member
at input byte 78 regardless of the adapter direction and input quantum.

The short-I/O case runs at O0, O1 and O2 in the native integration corpus
on Linux and Windows.

Use the [encoding adapters](encode-adapters.md) to produce raw or zlib
members over the same short-I/O callbacks and staging cursors.
