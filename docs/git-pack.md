# Native Git pack ingestion

Import `git_pack_core` alongside `git_object_core`. Create a reader with
`pack.new`, the repository's negotiated `Sha1` or `Sha256`, and the acquisition
limits. Supply borrowed byte chunks to `pack.feed!`. Each step reports the
number of input bytes it consumed and one of `NeedInput`, `PackEnd`, or a
sticky `Error`. The reader retains parser and inflater state across calls.
After `PackEnd`, the remainder of the current chunk belongs to the enclosing
protocol. For a standalone pack file, use `feed-exact!` and keep feeding until
the file reaches EOF so trailing bytes in later chunks also fail.

At the pack boundary, call `pack.finish` with the reader and a borrowed slice
of caller-owned, verified `GitObjectRecord` bases. Pass an empty slice for
self-contained acquisition. `finish` consumes the reader and returns the
verified store or an error. An unfinished reader reports `Truncated`.
`lookup-id` and `lookup-offset` borrow records from the verified store.
`object-count` counts all pack entries and `object-offset` enumerates offsets
in pack order. A duplicate with the same type and content retains both offsets.
REF uses the shallowest verified representation of its canonical ID. OFS
uses the entry at the named offset. Thin bases are rehashed under the
negotiated format before use. Missing producers report
`IncompleteDeltaGraph`. Dependencies blocked by the depth cap report
`DeltaLimit` once available bases have been considered.

Use a dedicated TypeLisp allocation scope for each acquisition. For example,
invoke your read, verify, and consume function as
`(with-arena staging (acquire-and-use-pack))`. Feed chunks, finish the reader,
and use the borrowed records within that function. The scope reclaims the
reader's staging buffers and the store together on exit, including on failure.
The reader resets one zlib decoder for each member with
`zlib.decoder-reset!`, so one inflater history window and one growable output
buffer serve every member. The pack layer holds zero file handles and writes zero temporary
disk bytes.
The transport owns its input, its handles, and any surrounding protocol data.

## Limits and interruption

`default-limits` is the policy of package fetches, sized for a depth-one fetch
of a large repository; [packages.md](packages.md) lists the values users meet.
Callers can size the limits independently.

- `max-pack-bytes` includes the header, compressed member data, and trailer.
  `max-entries` and `max-index-bytes` bound the offset-ordered entry table
  and dependency, queue, and ID index storage before allocating them.
- `inflate` caps each member's compressed length, output length, history,
  work, and expansion. The entry header further bounds the inflated length.
  `max-inflated-bytes` caps the sum of stored object bodies and delta
  instruction bytes. Buffer space grows as bytes are produced.
- `max-inflate-work` bounds cumulative data-dependent inflater work: decoded
  symbols, emitted bytes, block tables, and zlib framing. Each member's
  decoder setup (721 workspace cells plus `inflate.window-bytes`) is charged
  to that member's `inflate.max-work` instead, so setup across a pack is at
  most `max-entries` times that amount.
- `delta` bounds object size, instruction bytes, depth, lookup probes, copied
  bytes, expansion, and work. Indexed waiters queue a delta when its base
  becomes available at a better depth. Each delta's content is reconstructed
  once, and later depth improvements reuse it.
  `max-object-bytes-total` bounds the sum of reconstructed object bytes and
  the bytes of any external bases verified during completion.
- Both feed functions and `finish` accept a checkpoint function. Return
  `false` on cancellation or when a caller deadline expires. Input
  processing checks between framing bytes or inflater steps of up to 4096
  input and output bytes. Reconstructing and hashing an individual object
  between checks is bounded by the object and delta work limits.

The raw trailer checks the preceding pack bytes under the repository
hash. Object IDs hash the uncompressed Git type, length, and contents.
[Git pack format](https://git-scm.com/docs/gitformat-pack)
[Git hash transition](https://git-scm.com/docs/hash-function-transition)

## Reference fixtures

The integration fixture file embeds raw pack bytes and expected object IDs
as hexadecimal. Linux and Windows run the same fixtures through the native
reader without external processes.

The `host-*` fixtures were generated with Git plumbing. The following recipe
works in Git Bash on Windows and with Git on Linux. Run it in a scratch
directory with `fmt=sha1` and repeat with `fmt=sha256`. Compare pack contents
and object IDs since compressor versions can choose different encodings.

```sh
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.test
export GIT_COMMITTER_NAME=Fixture GIT_COMMITTER_EMAIL=fixture@example.test
export GIT_AUTHOR_DATE=2001-01-01T00:00:00Z GIT_COMMITTER_DATE=2001-01-01T00:00:00Z
git init --quiet --bare --object-format="$fmt" "$fmt"
cd "$fmt"
for ((i=0; i<127; i++)); do printf 'line with common content\n'; done > prefix
old_blob=$({ cat prefix; printf 'line with common content\n'; } | git hash-object -w --stdin)
new_blob=$({ cat prefix; printf 'updated\n'; } | git hash-object -w --stdin)
old_tree=$(printf '100644 blob %s\tfile\n' "$old_blob" | git mktree)
new_tree=$(printf '100644 blob %s\tfile\n' "$new_blob" | git mktree)
old=$(printf 'base\n' | git commit-tree "$old_tree")
new=$(printf 'update\n' | git commit-tree "$new_tree" -p "$old")
tag=$(printf 'object %s\ntype commit\ntag fixture\ntagger Fixture <fixture@example.test> 978307200 +0000\n\nfixture\n' "$new" | git mktag)
printf '%s\n' "$tag" > full-revs
printf '%s\n^%s\n' "$new" "$old" > thin-revs
git -c pack.threads=1 pack-objects --stdout --revs --compression=1 --window=50 --depth=16 --delta-base-offset < full-revs > host-ofs.pack
git -c pack.threads=1 pack-objects --stdout --revs --compression=1 --window=50 --depth=16 < full-revs > host-ref.pack
git -c pack.threads=1 pack-objects --stdout --revs --compression=1 --window=50 --depth=16 --thin < thin-revs > host-thin.pack
```

The small `mixed` fixture was constructed with Python's reference
`struct.pack`, `zlib.compress`, and `hashlib` on the following inputs.
Use PACK version 2 for SHA-1 and version 3 for SHA-256 and append the
corresponding digest of all preceding bytes. The base ID is the digest of
`blob 5\0hello`.

| Entry | Type | Inflated bytes in hexadecimal | Base |
| --- | --- | --- | --- |
| 1 | REF_DELTA | `050b90050620776f726c64` | ID of the third entry |
| 2 | OFS_DELTA | `0b0c900b0121` | Encoded byte distance to the first entry |
| 3 | Blob | `68656c6c6f` | |
| 4 | Blob | Empty | |
| 5 | Blob | `68656c6c6f` | |

The error fixtures use independently hashed headers or altered entry bytes so
the reader must validate individual fields. The driver also flips one bit at
each byte position, checks every truncated prefix, and feeds the valid
fixtures at every split point and byte by byte.
